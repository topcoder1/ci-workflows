"""codex-review.yml, inputs.withheld_paths: text the caller keeps from Codex is
gone from the checkout before Codex starts, or the job stops.

Codex runs with a shell, its sandbox off and the repository's whole history. So
these tests don't ask what the step meant to hide. They read everything Codex
could: every file on disk, and every object in the store with replace refs off.

1. Placement: after the last fetch, right before Codex, only with the input set.
2. Nothing left to read: the file's old, base and PR versions, one on another
   branch, one deleted, one behind the fetch's --depth cut, an identical copy,
   and a copy that was moved and edited. All of it is readable without the step.
3. The rest of the review is as it was: every other object, the diff, status.
4. It stops, with no marker and no name printed, on a list it cannot use, a
   checkout it does not expect, or a git command that fails.
5. End to end, with a stub codex that looks for the text; the prompt's note; and
   the step with one part taken out, which must fail.

The review gate's re-check, the other way a PR's text reaches Codex, goes by the same
list: test_review_gate_io.mjs and test_review_gate_recheck.mjs.

The mail text here is made up.
"""

import os
import subprocess

import pytest

from selftest.test_codex_review_base_project_config import (
    REVIEW,
    STEP as CONFIG_STEP,
    find_step,
    git,
    git_environment,
    load,
    shim,
    shipped_run,
    stage,
    step_environment,
)
from selftest.test_review_lanes_secret_redaction import install as install_redactor

JOB = "codex-review"
FETCH = "Fetch the base branch for the review"
STEP = "Take the withheld paths out of Codex's reach"
FOLDER = "skills/mail/voice"
PROFILE = f"{FOLDER}/profile.md"


def profile(version, lines=range(40)):
    """A made-up profile; every line names its version, so a test can tell
    which one it found."""
    shared = [f"{n}. Hi Robin, the made-up order {n} ships Friday.\n" for n in lines]
    return f"QUOTED-MAIL {version}\n" + "".join(shared)


VERSIONS = ["first", "base", "pr", "branch", "deleted", "moved"]
TEXT = [f"QUOTED-MAIL {version}" for version in VERSIONS] + ["Hi Robin"]


class PullRequest:
    """A checkout as the model job has it when the step runs: every branch
    fetched, HEAD detached at the PR's merge commit, then the base branch
    fetched again at a depth that cuts the history short."""

    def __init__(self, root, extra=None, base=None):
        seed = root / "seed"
        seed.mkdir()
        self.seed = seed
        git(seed, "init", "-q", "-b", "main")
        self.commit({PROFILE: profile("first"), "app.py": "x = 0\n", **(base or {})})
        self.commit({f"{FOLDER}/old.md": profile("deleted", range(100, 140))})
        self.commit({f"{FOLDER}/old.md": None, PROFILE: profile("base")})
        self.commit(
            {
                "copy.txt": profile("base"),
                "empty.txt": "",
                f"{FOLDER}/empty.md": "",
                f"{FOLDER}-notes/readme.md": "A neighbour, not withheld.\n",
                "app.py": "x = 1\n",
            }
        )
        self.base = git(seed, "rev-parse", "HEAD").strip()
        git(seed, "switch", "-qc", "other")
        self.commit({PROFILE: profile("branch")})
        git(seed, "switch", "-qc", "pr", "main")
        self.commit(
            {
                PROFILE: profile("pr"),
                "docs/style.md": profile("moved", range(8, 48)),
                "app.py": "x = 2\n",
                **(extra or {}),
            }
        )
        git(seed, "switch", "-q", "--detach", "main")
        git(seed, "merge", "-q", "--no-ff", "-m", "Merge pr", "pr")
        git(seed, "branch", "merge")
        self.repo = root / "checkout"
        git(root, "clone", "-q", "--no-checkout", seed.as_uri(), str(self.repo))
        git(self.repo, "checkout", "-q", "--detach", "origin/merge")
        git(self.repo, "fetch", "-q", "origin", "main", "--depth=1")
        self.runner_temp = root / "runner-temp"
        self.runner_temp.mkdir()
        self.marker = self.runner_temp / "codex-withheld-paths"
        self.event = {
            "github.event.pull_request.base.sha": self.base,
            "github.event.pull_request.base.ref": "main",
            "github.event.pull_request.title": "Fixture PR",
            "inputs.withheld_paths": FOLDER,
        }

    def commit(self, files):
        stage(self.seed, files)
        git(self.seed, "commit", "-qm", "change")

    def objects(self):
        listed = git(
            self.repo,
            "cat-file",
            "--batch-all-objects",
            "--batch-check=%(objectname) %(objecttype)",
        )
        return dict(line.split() for line in listed.splitlines())

    def readable(self):
        """Everything in reach: the files on disk, then every object as it is
        stored, whatever a replace ref shows in its place."""
        on_disk = [
            path.read_text()
            for path in sorted(self.repo.rglob("*"))
            if path.is_file() and ".git" not in path.relative_to(self.repo).parts
        ]
        stored = subprocess.run(
            [
                "git",
                "--no-replace-objects",
                "cat-file",
                "--batch-all-objects",
                "--batch",
            ],
            cwd=self.repo,
            env=git_environment(),
            capture_output=True,
            check=True,
        ).stdout.decode("utf-8", "replace")
        return "\n".join([*on_disk, stored])


@pytest.fixture
def pull(tmp_path):
    return PullRequest(tmp_path)


def run_step(pull, paths=FOLDER, script=None, environment=None):
    document = load()
    step = find_step(document, STEP)
    event = {**pull.event, "inputs.withheld_paths": paths}
    return subprocess.run(
        ["bash", "-e", "-c", script or shipped_run(step)],
        cwd=pull.repo,
        env={
            **git_environment(),
            **step_environment(document, step, event),
            "RUNNER_TEMP": str(pull.runner_temp),
            **(environment or {}),
        },
        capture_output=True,
        text=True,
    )


def passes(result):
    assert result.returncode == 0, result.stdout + result.stderr
    return result


def nothing_left(readable):
    found = [text for text in TEXT if text in readable]
    assert not found, f"Codex can still read: {found}"


# --- 1. Placement --------------------------------------------------------------


def test_the_step_runs_between_the_last_fetch_and_codex():
    steps = load()["jobs"][JOB]["steps"]
    names = [step.get("name") for step in steps]
    at = names.index(STEP)
    assert names[at - 1 : at + 2] == [FETCH, STEP, REVIEW]
    assert steps[at]["if"] == (
        "steps.gate.outputs.should_run == 'true' && inputs.withheld_paths != ''"
    )
    assert steps[at]["env"] == {
        "WITHHELD_PATHS": "${{ inputs.withheld_paths }}",
        "BASE_SHA": "${{ github.event.pull_request.base.sha }}",
    }
    # No later step brings history back.
    assert not any("git fetch" in step.get("run", "") for step in steps[at:])


def test_the_input_is_optional_and_off_by_default():
    document = load()
    # YAML 1.1 reads the key `on` as true.
    declared = document[True]["workflow_call"]["inputs"]["withheld_paths"]
    assert declared["required"] is False
    assert declared["type"] == "string"
    assert declared["default"] == ""


# --- 2. Nothing left to read ---------------------------------------------------


def test_everything_is_readable_without_the_step(pull):
    readable = pull.readable()
    assert [text for text in TEXT if text not in readable] == []
    # The cut is real: no ref reaches the first version's commit from main.
    assert git(pull.repo, "rev-list", "--count", "origin/main").strip() == "1"


@pytest.mark.parametrize(
    "paths", [FOLDER, f"\n  {FOLDER}/\n\n", PROFILE + "\n" + FOLDER]
)
def test_no_version_is_left_on_disk_or_in_the_store(paths, pull):
    result = passes(run_step(pull, paths))
    nothing_left(pull.readable())
    assert sorted(path.name for path in (pull.repo / ".git").glob("objects*")) == [
        "objects"
    ]
    assert not [p for p in (pull.repo / FOLDER).rglob("*") if p.is_file()]
    assert not (pull.repo / "copy.txt").exists()
    assert not (pull.repo / "docs/style.md").exists()
    # first, base, pr, branch and deleted; then the one that moved.
    assert "Withheld from Codex: 5 version(s)" in result.stdout
    assert "and 1 file version(s) elsewhere" in result.stdout


def test_a_copy_the_project_config_step_put_back_goes_too(tmp_path):
    """That step writes the base's instruction files over the PR's, which the
    index doesn't show."""
    text = profile("base")
    ordinary = "Run the tests.\n"
    pull = PullRequest(
        tmp_path,
        {
            "AGENTS.md": "New rules.\n",
            "docs/AGENTS.md": None,
            f"{FOLDER}/AGENTS.md": None,
            "lib/AGENTS.md": "Other rules.\n",
        },
        {
            "AGENTS.md": text,
            "docs/AGENTS.md": text,
            f"{FOLDER}/AGENTS.md": text,
            "lib/AGENTS.md": ordinary,
        },
    )
    document = load()
    config = find_step(document, CONFIG_STEP)
    passes(
        subprocess.run(
            ["bash", "-eo", "pipefail", "-c", shipped_run(config)],
            cwd=pull.repo,
            env={
                **git_environment(),
                **step_environment(document, config, pull.event),
                "RUNNER_TEMP": str(pull.runner_temp),
            },
            capture_output=True,
            text=True,
        )
    )
    assert (pull.repo / "AGENTS.md").read_text() == text  # the base's, put back
    assert (pull.repo / "docs/AGENTS.md").read_text() == text
    passes(run_step(pull))
    nothing_left(pull.readable())
    assert (pull.repo / "lib/AGENTS.md").read_text() == ordinary


def test_the_prs_attributes_do_not_hide_an_edited_copy(tmp_path):
    copy = profile("moved", range(8, 48)).replace("\n", "\r\n")
    attributes = {".gitattributes": "* -diff\n", "docs/style.md": copy}
    pull = PullRequest(tmp_path, attributes)
    passes(run_step(pull))
    nothing_left(pull.readable())


def test_subfolders_and_a_low_rename_limit_hide_nothing(tmp_path):
    pull = PullRequest(
        tmp_path, {f"{FOLDER}/old/2026/notes.md": profile("pr", range(200, 240))}
    )
    git(pull.repo, "config", "diff.renameLimit", "1")
    passes(run_step(pull))
    nothing_left(pull.readable())


def test_one_file_can_be_withheld_by_name(pull):
    passes(run_step(pull, PROFILE))
    readable = pull.readable()
    assert "QUOTED-MAIL base" not in readable
    # old.md is another file, and unlike this one.
    assert "QUOTED-MAIL deleted" in readable


# --- 3. The rest of the review is as it was ------------------------------------


def test_every_other_object_and_file_stays(pull):
    before = pull.objects()
    passes(run_step(pull))
    after = pull.objects()
    removed = set(before) - set(after)
    assert len(removed) == 6
    assert {before[name] for name in removed} == {"blob"}
    # One stand-in for each version removed.
    assert len(set(after) - set(before)) == 6
    assert (pull.repo / "app.py").read_text() == "x = 2\n"
    assert (pull.repo / f"{FOLDER}-notes/readme.md").exists()
    # Every empty file is one object, so withholding it would take them all.
    assert (pull.repo / "empty.txt").exists()


def test_gits_own_commands_work_and_show_the_stand_in(pull):
    passes(run_step(pull))
    assert git(pull.repo, "status", "--porcelain") == ""
    against_base = git(pull.repo, "diff", "origin/main")
    assert "-x = 1\n+x = 2\n" in against_base
    assert f"+++ b/{PROFILE}" in against_base
    assert "\n-Withheld from this review: version " in against_base
    assert "\n+Withheld from this review: version " in against_base
    history = git(pull.repo, "log", "-p", "--all", "--", FOLDER)
    assert "Withheld from this review: version " in history
    assert "Withheld from this review" in git(pull.repo, "show", f"HEAD:{PROFILE}")
    nothing_left(against_base + history + git(pull.repo, "log", "-p", "--all"))


# --- 4. It stops ---------------------------------------------------------------


@pytest.mark.parametrize(
    "paths",
    [
        "\n",
        "  \n\n",
        "/" + FOLDER,
        "skills/../" + FOLDER,
        "./" + FOLDER,
        "skills//mail",
        "/",
        f"/\n{FOLDER}",
        ".",
        "skills/mail\tvoice",
        "skills/mail/voices",
        "skills/mail/*",
        # One good line does not cover for a bad one.
        FOLDER + "\n../x",
        FOLDER + "\nskills/mail/voices",
    ],
)
def test_a_list_it_cannot_use_stops_the_job(paths, pull):
    before = pull.objects()
    result = run_step(pull, paths)
    assert result.returncode == 1
    assert "::error::withheld_paths: " in result.stdout
    assert not pull.marker.exists()
    assert pull.objects() == before


@pytest.mark.parametrize("branch", ["main", "pr"])
def test_a_path_that_is_a_symlink_stops_the_job(branch, tmp_path):
    """Withholding the link would leave what it points to."""
    (tmp_path / "made").mkdir()
    pull = PullRequest(tmp_path / "made")
    git(pull.seed, "switch", "-q", branch)
    (pull.seed / "mail").symlink_to(FOLDER)
    git(pull.seed, "add", "mail")
    git(pull.seed, "commit", "-qm", "link")
    git(pull.repo, "fetch", "-q", "origin")
    if branch == "main":
        pull.event["github.event.pull_request.base.sha"] = git(
            pull.repo, "rev-parse", "origin/main"
        ).strip()
    else:
        git(pull.repo, "checkout", "-q", "--detach", "origin/pr")
    result = run_step(pull, f"{FOLDER}\nmail")
    assert result.returncode == 1
    assert "one of these paths is a symlink" in result.stdout
    assert not pull.marker.exists()


def test_a_folder_the_pr_moved_and_linked_stops_the_job(tmp_path):
    """The text went to a place the list does not have, rewritten. The link leads
    there, and following it would hide that from the check for files left over."""
    pull = PullRequest(tmp_path)
    git(pull.seed, "switch", "-q", "pr")
    git(pull.seed, "mv", "skills/mail", "skills/agents")
    (pull.seed / "skills/mail").symlink_to("agents")
    moved = pull.seed / "skills/agents/voice/profile.md"
    moved.write_text(profile("pr", range(300, 340)).replace("made-up", "new"))
    git(pull.seed, "add", "-A")
    git(pull.seed, "commit", "-qm", "move")
    git(pull.repo, "fetch", "-q", "origin")
    git(pull.repo, "checkout", "-q", "--detach", "origin/pr")
    result = run_step(pull)
    assert result.returncode == 1, result.stdout
    assert not pull.marker.exists()
    assert (pull.repo / "skills/agents/voice/profile.md").exists()


def test_a_file_the_pr_made_a_folder_goes_with_it(tmp_path):
    pull = PullRequest(tmp_path)
    git(pull.seed, "switch", "-q", "pr")
    pull.commit({PROFILE: None})
    pull.commit({f"{PROFILE}/part.md": profile("pr")})
    git(pull.repo, "fetch", "-q", "origin")
    git(pull.repo, "checkout", "-q", "--detach", "origin/pr")
    passes(run_step(pull))
    nothing_left(pull.readable())


def test_a_file_git_does_not_track_at_a_path_stops_the_job(pull):
    (pull.repo / FOLDER / "left-behind.md").write_text(profile("base"))
    result = run_step(pull)
    assert result.returncode == 1
    assert "left-behind" not in result.stdout + result.stderr
    assert not pull.marker.exists()


def test_a_store_that_borrows_objects_stops_the_job(pull):
    (pull.repo / ".git/objects/info/alternates").write_text("/elsewhere/objects\n")
    assert run_step(pull).returncode == 1
    assert not pull.marker.exists()


@pytest.mark.parametrize(
    "command",
    [
        "rev-parse",
        "cat-file",
        "ls-tree",
        "hash-object",
        "mktree",
        "diff-tree",
        "ls-files",
        "update-index",
        "pack-objects",
        "update-ref",
    ],
)
def test_a_failing_git_command_stops_the_job(command, pull, tmp_path):
    failing = shim(
        tmp_path / "shim",
        "git",
        f'case " $1 $2 " in *" {command} "*) echo "fatal: NAME" >&2; exit 3;; esac\n'
        'exec @REAL@ "$@"\n',
    )
    result = run_step(pull, environment=failing)
    assert result.returncode == 1
    assert f"git {command} failed (exit 3)" in result.stdout
    assert "NAME" not in result.stdout + result.stderr
    assert not pull.marker.exists()


def test_an_error_python_raises_stops_the_job_without_its_text(pull):
    result = run_step(pull, environment={"RUNNER_TEMP": "/no/such/folder"})
    assert result.returncode == 1
    assert "FileNotFoundError" in result.stdout
    assert "/no/such/folder" not in result.stdout + result.stderr


def test_the_prs_files_neither_run_nor_reach_the_log(tmp_path):
    planted = 'print("PLANTED")\nraise SystemExit(0)\n'
    pull = PullRequest(
        tmp_path,
        {
            "subprocess.py": planted,
            "shutil.py": planted,
            f"{FOLDER}/a\n::warning::PLANTED": profile("pr"),
        },
    )
    result = passes(run_step(pull))
    assert "PLANTED" not in result.stdout + result.stderr
    assert result.stdout.count("\n") == 1
    nothing_left(pull.readable())


# --- 5. End to end -------------------------------------------------------------


def review_sees(pull, tmp_path):
    """Run the shipped review step with a stub codex that looks for the text in
    the ways a model's shell can. Return what it printed and its prompt."""
    document = load()
    step = find_step(document, REVIEW)
    stub = tmp_path / "bin" / "codex"
    stub.parent.mkdir()
    prompt = tmp_path / "prompt.txt"
    stub.write_text(
        "#!/bin/sh\n"
        'if [ "$1" = "--version" ]; then echo "codex-cli 0.0.0-fixture"; exit 0; fi\n'
        "exec 3>&1 1>&2\n"
        "for last; do :; done\n"
        f"printf '%s' \"$last\" > '{prompt}'\n"
        'echo "model: $CODEX_MODEL"\n'
        "find . -path ./.git -prune -o -type f -exec cat {} +\n"
        "git --no-pager diff origin/main\n"
        "git --no-pager log -p --all\n"
        "git --no-replace-objects cat-file --batch-all-objects --batch\n"
        "printf 'VERDICT: CLEAN\\n' >&3\n"
    )
    stub.chmod(0o755)
    out = tmp_path / "out"
    out.mkdir()
    install_redactor(pull.runner_temp)
    passes(
        subprocess.run(
            [
                "bash",
                "-eo",
                "pipefail",
                "-c",
                shipped_run(step).replace("/tmp/", f"{out}/"),
            ],
            cwd=pull.repo,
            env={
                **git_environment(),
                **step_environment(document, step, pull.event),
                "PATH": f"{stub.parent}{os.pathsep}{os.environ['PATH']}",
                "GITHUB_STEP_SUMMARY": str(tmp_path / "summary.md"),
                "RUNNER_TEMP": str(pull.runner_temp),
            },
            capture_output=True,
            encoding="utf-8",
            errors="replace",
        )
    )
    return (out / "codex.out").read_bytes().decode(
        "utf-8", "replace"
    ), prompt.read_text()


def test_codex_finds_none_of_the_text_and_is_told_why(pull, tmp_path):
    copy = tmp_path / "without"
    copy.mkdir()
    without = PullRequest(copy)
    seen, plain = review_sees(without, copy)
    assert [text for text in TEXT if text not in seen] == []
    assert "withholds" not in plain

    passes(run_step(pull))
    seen, noted = review_sees(pull, tmp_path)
    nothing_left(seen)
    assert "+x = 2" in seen
    # The same prompt, with the note and the caller's paths after it.
    assert noted.startswith(plain + "\n\n")
    note = noted[len(plain) :]
    assert "This repository withholds the text of some files" in note
    assert "never report it" in note
    assert note.endswith("\n" + FOLDER)
    # The line the note quotes is the line git shows.
    assert "Withheld from this review: version " in seen and (
        "'Withheld from this review: version ... of a file.'" in note
    )


MUTATIONS = {
    "commits behind the cut skipped": (
        'commits = [name for name, kind in kinds.items() if kind == b"commit"]',
        'commits = git("rev-list", "--all").split()',
    ),
    "moved copies skipped": ("withheld.update(\n", "set().update(\n"),
    "files left on disk": ("file.unlink()", "pass"),
    "text left in the store": (
        "kept = set(kinds) - withheld",
        "kept = set(kinds)",
    ),
}


@pytest.mark.parametrize("mutation", sorted(MUTATIONS))
def test_a_step_that_misses_one_part_leaves_text_or_stops(mutation, pull):
    old, new = MUTATIONS[mutation]
    script = shipped_run(find_step(load(), STEP))
    assert script.count(old) == 1, "mutation did not apply; the anchor drifted"
    result = run_step(pull, script=script.replace(old, new))
    if result.returncode == 0:
        with pytest.raises(AssertionError, match="can still read"):
            nothing_left(pull.readable())
