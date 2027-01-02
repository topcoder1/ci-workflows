"""The Claude lanes review with the base branch's instruction files.

Claude Code reads instructions from the checkout it runs in, and in the three
lanes that run it there (the review, the adversarial pass, the verifier) that
is the PR's tree. claude-code-action puts the base branch's copies back at the
root; the step "Review with the base branch's instruction files" does it at
any depth, before the CLI is installed or run, as codex-review.yml does for
Codex (test_codex_review_base_project_config.py).

What the CLI reads was measured on 2.1.355 with a stand-in API, on a
case-sensitive disk, as the runner's is. When a tool opens a file in a folder:
CLAUDE.md, CLAUDE.local.md, .claude/CLAUDE.md and .claude/rules/**/*.md there,
and, unless the Skill tool is denied, the descriptions in .claude/skills/;
whatever those import with @path, of any file type, through four files; and
all of it through symlinks. Not read: agents, commands, output styles and
settings in a folder's .claude/, the same names in other letter case, a folder
named CLAUDE.md. AGENTS.md is read from 2.1.277 on, unless the plugin that
does it is off (claude-review.yml turns it off). The action's own copy of the
PR's root files, .claude-pr/, is a folder like any other.

COVERED and NOT_COVERED hardcode the names; nothing here is read from the
step but its text, which is run as shipped.
"""

import json
import os
import re
import shutil
import subprocess
from pathlib import Path

import pytest
import yaml

from selftest.test_codex_review_base_project_config import (
    Checkout,
    Gitlink,
    Symlink,
    filesystem_stores_a_non_utf8_name,
    git,
    git_environment,
    shim,
)

ROOT = Path(__file__).resolve().parents[1]
STEP = "Review with the base branch's instruction files"
INSTALL = (
    "Pre-install Claude Code binary (workaround anthropics/claude-code-action#1290)"
)
ACTION = "anthropics/claude-code-action@"
# workflow file -> (job, the step's `if`)
LANES = {
    "claude-review.yml": (
        "review",
        "${{ steps.bot_check.outputs.skipped != 'true' "
        "&& github.event.pull_request.number }}",
    ),
    "claude-adversarial-review.yml": ("adversarial-review", None),
    "verifier-on-high-risk.yml": (
        "verify",
        "steps.classify.outputs.matched == 'yes'",
    ),
}

# Names the step takes off disk when only the PR has them.
COVERED = [
    "CLAUDE.md",
    "CLAUDE.local.md",
    "AGENTS.md",
    ".claude/rules/r.md",
    "src/CLAUDE.md",
    "src/CLAUDE.local.md",
    "src/AGENTS.md",
    "src/.claude/CLAUDE.md",
    "src/.claude/rules/deep/er/r.md",
    "src/.claude/skills/s/SKILL.md",
    "src/.claude/agents/a.md",
    "src/.claude/commands/c.md",
    "a/b/c/CLAUDE.md",
]
# Names close to those that it leaves alone.
NOT_COVERED = [
    "lower/claude.md",
    "title/Claude.md",
    "src/CLAUDE.mdx",
    "src/CLAUDE.md.orig",
    "src/XCLAUDE.md",
    "src/CLAUDE_md",
    "src/CLAUDE.other.md",
    "src/.claudeignore",
    "src/claude/rules/r.md",
    "src/rules/r.md",
]


def load(workflow):
    return yaml.safe_load((ROOT / ".github" / "workflows" / workflow).read_text())


def steps_of(workflow):
    return load(workflow)["jobs"][LANES[workflow][0]]["steps"]


def the_step(workflow="claude-review.yml"):
    steps = [s for s in steps_of(workflow) if s.get("name") == STEP]
    assert len(steps) == 1, f"{workflow}: expected one step named {STEP!r}"
    return steps[0]


def run_step(checkout, base=None, environment=None):
    run = the_step()["run"]
    assert "${{" not in run, "the runner would substitute into this script"
    return subprocess.run(
        ["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", run],
        cwd=checkout.repo,
        env={
            **git_environment(),
            "BASE_SHA": checkout.base if base is None else base,
            "GIT_LFS_SKIP_SMUDGE": the_step()["env"]["GIT_LFS_SKIP_SMUDGE"],
            "GITHUB_OUTPUT": str(checkout.runner_temp / "output"),
            "RUNNER_TEMP": str(checkout.runner_temp),
            **(environment or {}),
        },
        capture_output=True,
        encoding="utf-8",
        errors="surrogateescape",
    )


def note_of(checkout):
    """The step's output for the prompt, as the runner reads it."""
    output = checkout.runner_temp / "output"
    if not output.exists():
        return ""
    first, *lines, last = output.read_text().splitlines()
    assert (first, last) == ("note<<END_OF_NOTE", "END_OF_NOTE")
    assert "END_OF_NOTE" not in lines
    return "\n".join(lines)


def after_the_step(tmp_path, base, pr, **options):
    """The checkout of a PR that changes `base` as `pr` says, once the step
    has run."""
    checkout = Checkout(tmp_path, {"app.py": "x = 1\n", **base}, pr, **options)
    result = run_step(checkout)
    assert result.returncode == 0, result.stdout + result.stderr
    return checkout


def assert_git_shows_the_pr(checkout):
    """git reads as if the PR's files were on disk, whatever diff is run."""
    committed = git(checkout.repo, "diff", "--no-renames", "origin/main", "HEAD")
    assert git(checkout.repo, "diff", "--no-renames", "origin/main") == committed
    assert git(checkout.repo, "diff") == ""


# --- Placement ---------------------------------------------------------------


@pytest.mark.parametrize("workflow", sorted(LANES))
def test_the_step_runs_before_the_cli_is_installed_or_run(workflow):
    steps = steps_of(workflow)
    step = the_step(workflow)
    names = [s.get("name") for s in steps]
    model = [i for i, s in enumerate(steps) if s.get("uses", "").startswith(ACTION)]
    assert len(model) == 1
    assert names.index(STEP) < names.index(INSTALL) < model[0]
    # Nothing in between checks a tree out over it.
    between = steps[names.index(STEP) + 1 : model[0]]
    assert [s["uses"] for s in between if "uses" in s] == []
    assert step.get("if") == LANES[workflow][1]
    assert step["env"] == {
        "BASE_SHA": "${{ github.event.pull_request.base.sha }}",
        "GIT_LFS_SKIP_SMUDGE": "1",
    }
    # A failure stops the job before the model.
    assert set(step) <= {"name", "id", "if", "env", "run"}


@pytest.mark.parametrize("workflow", sorted(LANES))
def test_the_cli_does_not_open_with_the_checkouts_git_status(workflow):
    # It holds the subjects of the last commits, the PR's. Measured on 2.1.355:
    # with this set, neither they nor the status are in the first request.
    (action,) = [s for s in steps_of(workflow) if s.get("uses", "").startswith(ACTION)]
    assert action["env"]["CLAUDE_CODE_DISABLE_GIT_INSTRUCTIONS"] == "1"


def test_every_lane_that_runs_the_cli_runs_one_script():
    lanes = {
        path.name
        for path in (ROOT / ".github" / "workflows").glob("*.yml")
        for job in load(path.name)["jobs"].values()
        for step in job.get("steps", [])
        if step.get("uses", "").startswith(ACTION)
    }
    assert lanes == set(LANES)
    assert len({the_step(workflow)["run"] for workflow in LANES}) == 1


# --- The names ---------------------------------------------------------------


def test_files_only_the_pr_has_come_off_disk(tmp_path):
    added = {name: "PR-head\n" for name in COVERED + NOT_COVERED}
    checkout = after_the_step(tmp_path, {}, added)
    assert checkout.tree() == {
        "app.py": "x = 1\n",
        **{name: "PR-head\n" for name in NOT_COVERED},
    }
    # git still lists every file the PR added but the root ones, which the
    # action puts back itself and leaves git to show as changed on disk.
    root = {"CLAUDE.md", "CLAUDE.local.md", "AGENTS.md", ".claude/rules/r.md"}
    listed = git(checkout.repo, "diff", "--name-only", "-z", "origin/main")
    assert set(filter(None, listed.split("\0"))) == set(added) - root


def test_files_the_pr_changes_or_deletes_are_the_bases(tmp_path):
    base = {
        "CLAUDE.md": "base root\n",
        "src/CLAUDE.md": "base src\n",
        "src/.claude/rules/r.md": "base rule\n",
        "lib/CLAUDE.md": "base lib\n",
    }
    checkout = after_the_step(
        tmp_path,
        base,
        {
            "CLAUDE.md": "PR-head\n",
            "src/CLAUDE.md": "PR-head\n",
            "src/.claude/rules/r.md": "PR-head\n",
            "lib/CLAUDE.md": None,
            "app.py": "x = 2\n",
        },
    )
    assert checkout.tree() == {**base, "app.py": "x = 2\n"}
    assert git(checkout.repo, "show", "HEAD:src/CLAUDE.md") == "PR-head\n"


def test_the_reviews_diff_keeps_the_prs_changes(tmp_path):
    # The diff the review reads is made between the commits: the same with
    # the step as without it.
    checkout = Checkout(
        tmp_path,
        {"src/CLAUDE.md": "base src\n"},
        {"src/CLAUDE.md": "PR-head src\n", "lib/CLAUDE.md": "PR-head lib\n"},
    )
    event = tmp_path / "event.json"
    event.write_text(
        json.dumps(
            {
                "pull_request": {
                    "user": {"login": "a"},
                    "base": {"ref": "main"},
                    "head": {"ref": "pr"},
                }
            }
        )
    )
    prepare = next(
        s for s in steps_of("claude-review.yml") if s.get("id") == "review_context"
    )

    def patch():
        output = tmp_path / "output"
        output.write_text("")
        subprocess.run(
            ["bash", "-c", prepare["run"]],
            cwd=checkout.repo,
            env={
                **git_environment(),
                "BASE_SHA": checkout.base,
                "HEAD_SHA": checkout.head,
                "GITHUB_WORKSPACE": str(checkout.repo),
                "GITHUB_OUTPUT": str(output),
                "GITHUB_EVENT_PATH": str(event),
            },
            check=True,
            capture_output=True,
        )
        directory = Path(output.read_text().strip().split("=", 1)[1])
        return (directory / "diff.patch").read_text()

    before = patch()
    assert "+PR-head src" in before and "+PR-head lib" in before
    result = run_step(checkout)
    assert result.returncode == 0, result.stdout + result.stderr
    assert patch() == before


# --- What they import --------------------------------------------------------


def test_files_the_bases_instructions_import_are_the_bases(tmp_path):
    base = {
        "CLAUDE.md": "Read @docs/guide.md, then @docs/my\\ notes.txt.\n",
        "docs/guide.md": "base guide\n@more.json\n",
        "docs/more.json": '"base more"\n',
        "docs/my notes.txt": "base notes\n",
        "src/CLAUDE.md": "**@../lib/style.md** and @absent.md#part\n",
        "lib/style.md": "base style\n",
        "src/.claude/rules/r.md": "- @../../imported.md\n",
        "src/imported.md": "base imported\n",
        "src/.claude/rules/deep\n/er/r.md": "@../../../../deeper.md\n",
        "src/deeper.md": "base deeper\n",
        # A no-break space ends a path for the CLI.
        "lib/CLAUDE.md": "@one.md\u00a0@two.md\n",
        "lib/one.md": "base one\n",
        "lib/two.md": "base two\n",
        "docs/other.md": "base other\n",
    }
    pr = {
        "docs/guide.md": "PR-head guide @../app.py\n",
        "docs/more.json": '"PR-head more"\n',
        "docs/my notes.txt": "PR-head notes\n",
        "lib/style.md": "PR-head style\n",
        "src/absent.md": "PR-head absent\n",
        "src/imported.md": "PR-head imported\n",
        "src/deeper.md": "PR-head deeper\n",
        "lib/two.md": "PR-head two\n",
    }
    # Left as the PR has them: a file nothing imports, and one only the PR's
    # own text imports.
    kept = {"docs/other.md": "PR-head other\n", "app.py": "x = 2\n"}
    checkout = after_the_step(tmp_path, base, {**pr, **kept})
    assert checkout.tree() == {**base, **kept}
    assert_git_shows_the_pr(checkout)


def test_the_prs_instructions_do_not_choose_what_is_put_back(tmp_path):
    checkout = after_the_step(
        tmp_path,
        {"CLAUDE.md": "base root\n"},
        {
            "CLAUDE.md": "@app.py\n",
            "src/CLAUDE.md": "@../app.py\n",
            "app.py": "x = 2\n",
        },
    )
    assert checkout.tree() == {"CLAUDE.md": "base root\n", "app.py": "x = 2\n"}


# --- Links, folders and other shapes ----------------------------------------

# (base, PR, working tree after the step)
SHAPES = {
    "a link the base has, to a file the PR changes": (
        {"src/CLAUDE.md": Symlink("../docs/notes.md"), "docs/notes.md": "base\n"},
        {"docs/notes.md": "PR-head\n"},
        {"src/CLAUDE.md": Symlink("../docs/notes.md"), "docs/notes.md": "base\n"},
    ),
    "an import beside the file a link leads to": (
        {
            "CLAUDE.md": Symlink("docs/notes.md"),
            "docs/notes.md": "@near.md\n",
            "docs/near.md": "base\n",
        },
        {"docs/near.md": "PR-head\n"},
        {
            "CLAUDE.md": Symlink("docs/notes.md"),
            "docs/notes.md": "@near.md\n",
            "docs/near.md": "base\n",
        },
    ),
    "a linked rules folder the PR adds to": (
        {"src/.claude/rules": Symlink("../../rules"), "rules/a.md": "base\n"},
        {
            "rules/a.md": "PR-head\n",
            "rules/b.md": "PR-head\n",
            "rules/more": Symlink("../other"),
            "other/c.md": "PR-head\n",
        },
        {
            "src/.claude/rules": Symlink("../../rules"),
            "rules/a.md": "base\n",
            "other/c.md": "PR-head\n",
        },
    ),
    "a linked .claude the PR adds to": (
        {".claude": Symlink("conf/claude"), "conf/claude/CLAUDE.md": "base\n"},
        {"conf/claude/settings.json": "{}\n", "conf/other.json": "{}\n"},
        {
            ".claude": Symlink("conf/claude"),
            "conf/claude/CLAUDE.md": "base\n",
            "conf/other.json": "{}\n",
        },
    ),
    "a link with .. after a linked folder": (
        {
            "src/CLAUDE.md": Symlink("../linked/../notes.md"),
            "linked": Symlink("deep/er"),
            "deep/er/keep": "base\n",
            "deep/notes.md": "base\n",
            "notes.md": "base\n",
        },
        {"deep/notes.md": "PR-head\n", "notes.md": "PR-head\n"},
        {
            "src/CLAUDE.md": Symlink("../linked/../notes.md"),
            "linked": Symlink("deep/er"),
            "deep/er/keep": "base\n",
            "deep/notes.md": "base\n",
            "notes.md": "PR-head\n",
        },
    ),
    "a link up from a folder the PR makes a link": (
        {
            "src/.claude/rules": Symlink("../../docs/x/../rules"),
            "docs/x/keep": "base\n",
            "docs/rules/a.md": "base\n",
        },
        {
            "docs/x/keep": None,
            "docs/x": Symlink("../other/x"),
            "other/x/keep": "PR-head\n",
            "other/rules/r.md": "PR-head\n",
        },
        {
            "src/.claude/rules": Symlink("../../docs/x/../rules"),
            "docs/x/keep": "base\n",
            "docs/rules/a.md": "base\n",
            "other/x/keep": "PR-head\n",
            "other/rules/r.md": "PR-head\n",
        },
    ),
    "a path that leaves the checkout and comes back": (
        {"CLAUDE.md": "@../checkout/docs/guide.md\n", "docs/guide.md": "base\n"},
        {"docs/guide.md": "PR-head\n"},
        {"CLAUDE.md": "@../checkout/docs/guide.md\n", "docs/guide.md": "base\n"},
    ),
    "a submodule with an imported file the PR makes a folder": (
        {"CLAUDE.md": "@shared/guide.md\n", "shared": Gitlink()},
        {"shared": None, "shared/guide.md": "PR-head\n", "shared/x.py": "y = 2\n"},
        {"CLAUDE.md": "@shared/guide.md\n", "shared/x.py": "y = 2\n"},
    ),
    "a submodule with an imported file the PR makes a link": (
        {"CLAUDE.md": "@shared/guide.md\n", "shared": Gitlink()},
        {"shared": Symlink("other"), "other/guide.md": "PR-head\n"},
        {"CLAUDE.md": "@shared/guide.md\n", "other/guide.md": "PR-head\n"},
    ),
    "a .claude submodule the PR makes a folder": (
        {"src/.claude": Gitlink()},
        {"src/.claude": None, "src/.claude/rules/r.md": "PR-head\n"},
        {},
    ),
    "a submodule's folder the base imports": (
        {"CLAUDE.md": "@shared\n", "shared": Gitlink()},
        {"src/CLAUDE.md": "PR-head\n"},
        {"CLAUDE.md": "@shared\n"},
    ),
    "a renamed CLAUDE.md": (
        {"src/CLAUDE.md": "base, and long enough to count as a rename\n" * 9},
        {
            "src/CLAUDE.md": None,
            "lib/CLAUDE.md": "base, and long enough to count as a rename\n" * 9,
        },
        {"src/CLAUDE.md": "base, and long enough to count as a rename\n" * 9},
    ),
    "an import through a linked folder": (
        {
            "CLAUDE.md": "@linked/guide.md\n",
            "linked": Symlink("docs"),
            "docs/guide.md": "base\n",
        },
        {"docs/guide.md": "PR-head\n"},
        {
            "CLAUDE.md": "@linked/guide.md\n",
            "linked": Symlink("docs"),
            "docs/guide.md": "base\n",
        },
    ),
    "a CLAUDE.md the PR makes a link": (
        {"src/CLAUDE.md": "base\n"},
        {"src/CLAUDE.md": Symlink("../notes.md"), "notes.md": "PR-head\n"},
        {"src/CLAUDE.md": "base\n", "notes.md": "PR-head\n"},
    ),
    "a .claude the PR adds as a link": (
        {},
        {"src/.claude": Symlink("../other"), "other/rules/r.md": "PR-head\n"},
        {"other/rules/r.md": "PR-head\n"},
    ),
    "an imported file's folder the PR makes a link": (
        {"CLAUDE.md": "@docs/guide.md\n", "docs/guide.md": "base\n"},
        {
            "docs/guide.md": None,
            "other/guide.md": "PR-head\n",
            "docs": Symlink("other"),
        },
        {
            "CLAUDE.md": "@docs/guide.md\n",
            "docs/guide.md": "base\n",
            "other/guide.md": "PR-head\n",
        },
    ),
    "a linked skills folder the PR makes a real one": (
        {".claude/skills": Symlink("../skills"), "skills/s/SKILL.md": "base\n"},
        {".claude/skills": None, ".claude/skills/s/SKILL.md": "PR-head\n"},
        {".claude/skills": Symlink("../skills"), "skills/s/SKILL.md": "base\n"},
    ),
    "a CLAUDE.md the PR makes a folder": (
        {"src/CLAUDE.md": "base\n"},
        {"src/CLAUDE.md": None, "src/CLAUDE.md/CLAUDE.md": "PR-head\n"},
        {"src/CLAUDE.md": "base\n"},
    ),
    "links that lead round in a circle": (
        {"CLAUDE.md": Symlink("b.md"), "b.md": Symlink("CLAUDE.md")},
        {"src/CLAUDE.md": "PR-head\n"},
        {"CLAUDE.md": Symlink("b.md"), "b.md": Symlink("CLAUDE.md")},
    ),
    "names with a line break, a glob and a runner command": (
        {"src/CLAUDE.md": "base\n", "ab/CLAUDE.md": "base\n"},
        {
            "s\nc/CLAUDE.md": "PR-head\n",
            "a*/CLAUDE.md": "PR-head\n",
            "[a]b/CLAUDE.md": "PR-head\n",
            ":(exclude)src/CLAUDE.md": "PR-head\n",
            "##" + "[debug]x/CLAUDE.md": "PR-head\n",
        },
        {"src/CLAUDE.md": "base\n", "ab/CLAUDE.md": "base\n"},
    ),
}


@pytest.mark.parametrize("shape", sorted(SHAPES))
def test_the_base_is_put_back_whatever_shape_the_pr_gives_it(shape, tmp_path):
    base, pr, after = SHAPES[shape]
    checkout = after_the_step(tmp_path, base, pr)
    assert checkout.tree() == {"app.py": "x = 1\n", **after}
    # Root files are the action's to put back, and git shows those as changed.
    if not any(path.startswith(".claude/") for path in pr):
        assert_git_shows_the_pr(checkout)


def test_a_link_out_of_the_checkout_is_not_written_through(tmp_path):
    outside = tmp_path / "outside"
    outside.mkdir()
    (outside / "CLAUDE.md").write_text("outside\n")
    checkout = after_the_step(
        tmp_path,
        {"src/CLAUDE.md": "base\n"},
        {"src/CLAUDE.md": None, "src": Symlink(str(outside))},
    )
    assert checkout.tree() == {"app.py": "x = 1\n", "src/CLAUDE.md": "base\n"}
    assert (outside / "CLAUDE.md").read_text() == "outside\n"
    assert_git_shows_the_pr(checkout)


def test_a_gitlink_at_an_instruction_name_is_undone(tmp_path):
    base = {"src/CLAUDE.md": "base\n"}
    checkout = after_the_step(tmp_path, base, {}, gitlinks=["src/CLAUDE.md"])
    assert checkout.tree() == {"app.py": "x = 1\n", **base}


@pytest.mark.skipif(
    not filesystem_stores_a_non_utf8_name(),
    reason="this filesystem cannot store a file name that is not UTF-8",
)
def test_a_folder_whose_name_is_not_utf8_is_covered(tmp_path):
    name = os.fsdecode(b"x\xff/CLAUDE.md")
    checkout = after_the_step(tmp_path, {}, {name: "PR-head\n"})
    assert checkout.tree() == {"app.py": "x = 1\n"}


@pytest.mark.parametrize(
    "attribute", ["working-tree-encoding=UTF-16", "text eol=crlf", "ident"]
)
def test_the_files_are_written_with_the_bases_attributes(attribute, tmp_path):
    base = {"src/CLAUDE.md": "@guide.md $Id$\n", "src/guide.md": "base $Id$\n"}
    checkout = Checkout(tmp_path, base, {"src/.gitattributes": f"*.md {attribute}\n"})
    # The PR leaves the files themselves alone, so git's index has them as they
    # are on disk. In a real checkout they are older than the index, and git
    # then takes them for written; in the fixture's own second it looks inside.
    for name, text in base.items():
        assert (checkout.repo / name).read_bytes() != text.encode()
        os.utime(checkout.repo / name, (1_700_000_000, 1_700_000_000))
    git(checkout.repo, "update-index", "--refresh")
    result = run_step(checkout)
    assert result.returncode == 0, result.stdout + result.stderr
    for name, text in base.items():
        assert (checkout.repo / name).read_bytes() == text.encode()
    assert_git_shows_the_pr(checkout)


def test_a_file_lfs_keeps_stays_a_pointer(tmp_path):
    base = {
        ".gitattributes": "*.png filter=lfs\n",
        "src/.claude/skills/s/a.png": "base pointer\n",
    }
    pr = {"src/.claude/skills/s/a.png": "PR-head pointer\n"}
    checkout = Checkout(tmp_path, base, pr)
    # Stands in for git-lfs, which downloads unless told not to.
    git(
        checkout.repo,
        "config",
        "filter.lfs.smudge",
        '[ "$GIT_LFS_SKIP_SMUDGE" = 1 ] && cat',
    )
    git(checkout.repo, "config", "filter.lfs.required", "true")
    result = run_step(checkout)
    assert result.returncode == 0, result.stdout + result.stderr
    assert checkout.tree() == base
    # Control: without the setting the filter fails, and so does the step.
    git(checkout.repo, "checkout", "-q", "HEAD^{tree}", "--", ".gitattributes")
    refused = run_step(checkout, environment={"GIT_LFS_SKIP_SMUDGE": "0"})
    assert refused.returncode == 1, refused.stdout + refused.stderr


@pytest.mark.parametrize("workflow", sorted(LANES))
def test_the_actions_git_writes_with_the_bases_attributes(workflow, tmp_path):
    # The action takes the root files from the base branch itself.
    (action,) = [s for s in steps_of(workflow) if s.get("uses", "").startswith(ACTION)]
    source = action["env"]["GIT_ATTR_SOURCE"]
    base_sha = "github.event.pull_request.base.sha"
    # Without a PR (the review runs then too) git refuses an empty name.
    assert source == "${{ %s }}" % (
        f"{base_sha} || 'HEAD'" if workflow == "claude-review.yml" else base_sha
    )
    checkout = Checkout(
        tmp_path,
        {"CLAUDE.md": "base\n"},
        {".gitattributes": "CLAUDE.md working-tree-encoding=UTF-16\n"},
    )
    written = {}
    for name, extra in {
        "plain": {},
        "lane": {"GIT_ATTR_SOURCE": checkout.base},
    }.items():
        (checkout.repo / "CLAUDE.md").unlink()
        subprocess.run(
            ["git", "checkout", "refs/remotes/origin/main", "--", "CLAUDE.md"],
            cwd=checkout.repo,
            env={**git_environment(), **extra},
            check=True,
            capture_output=True,
        )
        written[name] = (checkout.repo / "CLAUDE.md").read_bytes()
    assert written["lane"] == b"base\n"
    assert written["plain"] != b"base\n", "the fixture's attribute does nothing"


# --- Beside the action's own restore -----------------------------------------


def test_the_actions_own_restore_still_works_after_the_step(tmp_path):
    # claude-code-action (src/github/operations/restore-config.ts, v1.0.290)
    # copies its root paths to .claude-pr/, deletes them, takes each from the
    # base branch's tip and resets the index. Here the branch has moved on, so
    # the tip's CLAUDE.md is also the merge commit's: an entry hidden from git
    # (skip-worktree) would not come back.
    checkout = Checkout(
        tmp_path,
        {"CLAUDE.md": "older\n", ".claude/rules/r.md": "older\n"},
        {
            "CLAUDE.md": "tip\n",
            ".claude/rules/r.md": "PR-head\n",
            "src/CLAUDE.md": "PR-head\n",
        },
    )
    repo = checkout.repo
    git(repo, "update-ref", "refs/remotes/origin/main", checkout.head + "~1")
    blob = git(repo, "rev-parse", "HEAD:CLAUDE.md").strip()
    git(repo, "read-tree", "--index-output=.git/tip-index", "refs/remotes/origin/main")
    tip = {**git_environment(), "GIT_INDEX_FILE": ".git/tip-index"}
    for command in (
        ["git", "update-index", "--cacheinfo", f"100644,{blob},CLAUDE.md"],
        ["git", "write-tree"],
    ):
        tree = subprocess.run(
            command, cwd=repo, env=tip, check=True, capture_output=True, text=True
        ).stdout.strip()
    commit = git(repo, "commit-tree", "-m", "tip", tree).strip()
    git(repo, "update-ref", "refs/remotes/origin/main", commit)

    result = run_step(checkout)
    assert result.returncode == 0, result.stdout + result.stderr
    shutil.copy(repo / "CLAUDE.md", tmp_path / "snapshot")
    (repo / "CLAUDE.md").unlink()
    shutil.rmtree(repo / ".claude")
    for path in ("CLAUDE.md", ".claude"):
        git(repo, "checkout", "refs/remotes/origin/main", "--", path)
    git(repo, "reset", "-q", "--", "CLAUDE.md", ".claude")
    assert checkout.tree() == {
        "CLAUDE.md": "tip\n",
        ".claude/rules/r.md": "older\n",
    }
    # Its copy of the PR's root files holds the base's.
    assert (tmp_path / "snapshot").read_text() == "older\n"


# --- PRs that change no instructions ------------------------------------------


def test_the_log_names_what_was_put_back(tmp_path):
    checkout = Checkout(
        tmp_path,
        {"CLAUDE.md": "@app.py\n", "app.py": "x = 1\n"},
        {"app.py": "x = 2\n", "a\n::error::b/CLAUDE.md": "PR-head\n"},
    )
    result = run_step(checkout)
    assert result.returncode == 0, result.stdout + result.stderr
    assert result.stdout.splitlines() == [
        "The instruction files on disk are the base commit's: 2 path(s).",
        "    | a\\n::error::b/CLAUDE.md",
        "    | app.py",
    ]


def test_the_prompt_says_which_files_on_disk_are_not_the_prs(tmp_path):
    base = {
        "CLAUDE.md": "@package.json @docs/caf\u00e9.md @docs/PR-only.md\n",
        "package.json": "base\n",
        "docs/caf\u00e9.md": "base\n",
    }
    pr = {
        "CLAUDE.md": "@app.py\n",
        "package.json": "PR-head\n",
        "docs/caf\u00e9.md": None,
        "app.py": "x = 2\n",
        "docs/PR-only.md": "PR-head\n",
        "src/.claude/rules/PR-name.md": "PR-head\n",
    }
    note = note_of(after_the_step(tmp_path, base, pr))
    # A paragraph of its own, that ends with the base's files and no other.
    assert note.startswith("\n\nSome files on disk are not this PR's version.")
    assert note.endswith(
        ' The base branch\'s too: "docs/caf\\u00e9.md", "package.json".'
    )
    assert not re.search("PR-name|PR-only|app.py", note)


@pytest.mark.parametrize("name", ["CLAUDE.md", ".claude/settings.json"])
def test_the_prompt_names_the_files_of_a_folder_put_back_whole(name, tmp_path):
    base = {f"src/{name}": "base\n", "src/app.py": "base\n"}
    pr = {**dict.fromkeys(base), "src": Symlink("lib"), "lib/app.py": "PR-head\n"}
    checkout = after_the_step(tmp_path, base, pr)
    assert (checkout.repo / "src" / "app.py").read_text() == "base\n"
    assert note_of(checkout).endswith(' The base branch\'s too: "src/app.py".')


def test_the_prompts_list_of_files_has_an_end(tmp_path):
    files = {f"docs/{n:02}-{'x' * 190}.md": "base\n" for n in range(23)}
    base = {"CLAUDE.md": " ".join("@" + name for name in files) + "\n", **files}
    note = note_of(after_the_step(tmp_path, base, dict.fromkeys(files, "PR-head\n")))
    assert note.endswith('.md", 4 more.')
    assert note.count('"docs/') == 19 and len(note) < 5000


@pytest.mark.parametrize("workflow", sorted(LANES))
def test_each_lanes_prompt_takes_the_note(workflow):
    (action,) = [s for s in steps_of(workflow) if s.get("uses", "").startswith(ACTION)]
    assert the_step(workflow)["id"] == "base_instructions"
    note = "${{ steps.base_instructions.outputs.note }}"
    assert action["with"]["prompt"].count(note) == 1
    # Behind the end of a line, so that without it the prompt reads as before.
    assert re.search(
        r"(\.|\}\})" + re.escape(note) + r"(\n|$)", action["with"]["prompt"]
    )


def test_a_pr_that_changes_no_instructions_is_left_alone(tmp_path):
    checkout = Checkout(
        tmp_path,
        {
            "CLAUDE.md": "@docs/guide.md\n",
            "docs/guide.md": "base\n",
            "src/CLAUDE.md": "base\n",
            "app.py": "x = 1\n",
        },
        {"app.py": "x = 2\n", "docs/other.md": "PR-head\n"},
    )
    index = checkout.repo / ".git" / "index"
    before = (checkout.tree(), index.read_bytes(), index.stat().st_mtime_ns)
    result = run_step(checkout)
    assert result.returncode == 0, result.stdout + result.stderr
    assert "as the base has them" in result.stdout
    after = (checkout.tree(), index.read_bytes(), index.stat().st_mtime_ns)
    assert after == before
    assert note_of(checkout) == ""


# --- Fail closed --------------------------------------------------------------


CHANGED = ({"src/CLAUDE.md": "base\n"}, {"src/CLAUDE.md": "PR-head\n"})


@pytest.mark.parametrize("base", ["3" * 40, "", "a tree"])
def test_a_base_sha_that_is_no_commit_here_fails(base, tmp_path):
    checkout = Checkout(tmp_path, *CHANGED)
    if base == "a tree":
        base = git(checkout.repo, "rev-parse", checkout.base + "^{tree}").strip()
    result = run_step(checkout, base=base)
    assert result.returncode == 1, result.stdout + result.stderr
    assert "Failing closed" in result.stdout + result.stderr


@pytest.mark.parametrize(
    "call",
    [
        "cat-file -e",
        "ls-tree",
        "diff",
        "cat-file blob",
        "read-tree",
        "restore",
        "ls-files",
        "update-index",
    ],
)
def test_a_failing_git_call_fails_the_step(call, tmp_path):
    checkout = Checkout(tmp_path, *CHANGED)
    environment = shim(
        tmp_path / "shims",
        "git",
        'case " $* " in\n'
        f'  *" {call} "*) printf "fixture: %s\\n" "##" "[debug]x" | tr -d "\\n" >&2; exit 128 ;;\n'
        "esac\n"
        'exec @REAL@ "$@"\n',
    )
    result = run_step(checkout, environment=environment)
    output = result.stdout + result.stderr
    assert result.returncode == 1, output
    assert "Failing closed" in output
    assert "fixture: " in output


def test_gits_messages_cannot_run_as_a_runner_command(tmp_path):
    checkout = Checkout(tmp_path, *CHANGED)
    command = "##" + "[add-mask]0"
    environment = shim(
        tmp_path / "shims",
        "git",
        f"printf 'a\\r::stop-commands::x\\n{command}\\n' >&2\nexec @REAL@ \"$@\"\n",
    )
    result = run_step(checkout, environment=environment)
    assert result.returncode == 0, result.stdout + result.stderr
    lines = (result.stdout + result.stderr).replace("\r", "\n").split("\n")
    assert any("stop-commands" in line for line in lines)
    assert not [line for line in lines if line.lstrip().startswith("::")]
    assert not [line for line in lines if "##" + "[" in line]


def test_nothing_is_imported_from_the_checkout(tmp_path):
    modules = {
        f"{name}.py": "open('ran', 'w')\nraise SystemExit(0)\n"
        for name in ("os", "re", "subprocess", "sys", "posixpath", "site")
    }
    checkout = after_the_step(tmp_path, {}, {**modules, "src/CLAUDE.md": "PR-head\n"})
    assert checkout.tree() == {"app.py": "x = 1\n", **modules}
