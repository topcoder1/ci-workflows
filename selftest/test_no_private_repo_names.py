"""No tracked file of this public repository names a private repository.

ci-workflows is public, and so are its two owners, topcoder1 and
whois-api-llc; the names of their private repositories are not. Every tracked
file, and every tracked path, is held to one check: every `topcoder1/<repo>`
or `whois-api-llc/<repo>` reference, in any letter case, names a public
repository or one of the made-up repositories the tests and examples use.

- The owner must not follow a letter, a digit or `-` (that would be a longer
  owner's name), except the letter of an escape such as a newline's.
- The repository part ends at the first character outside [A-Za-z0-9._-]
  (so at `#`, `/` or `@`). Trailing dots are dropped, and so are as many
  trailing underscores as open Markdown emphasis right before the owner
  (an underscore after a backslash opens none, and emphasis opened earlier
  on the line is not recognized: the line fails); then a `.git` suffix, and
  then a `.wiki` suffix (a repository's wiki).
- A line is read twice, and fails if either reading names an unlisted
  repository: as written, with any escape inside a repository part decoded,
  and with the whole line decoded. Decoding covers percent escapes (a URL),
  HTML character references (a web page) and backslash escapes (a JSON or
  source string: u with four digits or braced digits, capital U with eight,
  x with two; and a backslash before `-`, `.`, `/` or `_`, as Markdown and
  JSON write them), and repeats until nothing changes. A line that still
  changes after MAX_PASSES, or whose escapes cannot be read, fails. Escapes no
  tool writes a name with (octal or named ones) and encoded blobs (such as
  base64) are not decoded: the check reads text, not disguise. Nor is a
  reference read that is not written as `owner/repo`: one with spaces around
  the slash, a shell's or a pattern's alternatives in place of the name, a
  name after dots alone (a pattern's `.*`, a path's `./`), the owner and the
  name given apart, or an owner right after another letter (a terminal color
  code, an option with no space).
- A symlink is checked by the target it names. A file holding a NUL byte (a
  UTF-16, UTF-32 or binary file) is checked with each NUL byte read as a
  space (it ends a field of binary metadata), and as UTF-16 and UTF-32
  either way round from every byte offset, so no file is checked by its path
  alone. The wrong way round, a listed name right before a wide character
  can lose its last letter, and the file then fails: put a space there.

This file holds no list of private names, hashed or otherwise: a hash of a
short name can be reversed by guessing. A private name written without its
owner is therefore not caught here.

A failure names the file, the line (0 is the file's own path) and the check,
but never quotes the line: the CI logs of this repository are public too. A
path is printed as it is, because it is what finds the file, and the pull
request that adds it shows it already.

When a test needs a made-up repository under one of the two owners, add it to
SYNTHETIC_REPOS after checking that no such repository exists. A repository
that is public goes in PUBLIC_REPOS the first time a file names it. A team
(`@<owner>/<team>`) or an owner's own path (`orgs/<owner>/<page>`) reads as a
repository too: reword it.
"""

import hashlib
import html
import os
import re
import subprocess
from pathlib import Path
from urllib.parse import unquote

import pytest

ROOT = Path(__file__).resolve().parents[1]

# The public repositories this tree refers to.
PUBLIC_REPOS = frozenset(
    {
        "topcoder1/ci-workflows",
        "topcoder1/jz_skills",
        "whois-api-llc/whoisxmlapi-samples",
    }
)

# Made-up repositories under the two owners, used by tests and examples. None
# of them exists. A shell suffix such as `$i` ends a name early, hence the
# entries that end in `-`.
SYNTHETIC_REPOS = frozenset(
    {
        "topcoder1/asm-contracts-v2",
        "topcoder1/asmx",
        "topcoder1/attaxion-portal",
        "topcoder1/attaxion_made_up",
        "topcoder1/baddate",
        "topcoder1/badfirstcheck",
        "topcoder1/badpadding",
        "topcoder1/badpage",
        "topcoder1/badscalar",
        "topcoder1/badscalarctx",
        "topcoder1/badsecondcheck",
        "topcoder1/badtoken",
        "topcoder1/bare5-a",
        "topcoder1/bare5-d",
        "topcoder1/bigfile",
        "topcoder1/blanklines",
        "topcoder1/blankroot",
        "topcoder1/branches",
        "topcoder1/brokencomment",
        "topcoder1/brokenyaml",
        "topcoder1/budget",
        "topcoder1/caller-on-main",
        "topcoder1/caller-on-release",
        "topcoder1/ci-workflow",
        "topcoder1/ci-workflows-fork",
        "topcoder1/clean-a",
        "topcoder1/commentonly",
        "topcoder1/crash-b",
        "topcoder1/deadline",
        "topcoder1/deadline-far",
        "topcoder1/dotfile",
        "topcoder1/down",
        "topcoder1/emptychecks",
        "topcoder1/emptycontext",
        "topcoder1/emptylist",
        "topcoder1/emptylisting",
        "topcoder1/emptyroot",
        "topcoder1/err-b",
        "topcoder1/example-dep",
        "topcoder1/example-repo",
        "topcoder1/failpage-",
        "topcoder1/filename",
        "topcoder1/find-a",
        "topcoder1/find-b",
        "topcoder1/find-c",
        "topcoder1/flaky",
        "topcoder1/foo",
        "topcoder1/fullshape",
        "topcoder1/gate1-c",
        "topcoder1/gate5-a",
        "topcoder1/gate6-b",
        "topcoder1/gated",
        "topcoder1/gone",
        "topcoder1/m10-names-found",
        "topcoder1/m10-names-producer",
        "topcoder1/m10-names-unread",
        "topcoder1/m10-padded-test",
        "topcoder1/m2-",
        "topcoder1/m2-external",
        "topcoder1/m2-repeated",
        "topcoder1/m4-slow",
        "topcoder1/m9b-producer",
        "topcoder1/m9b-scan",
        "topcoder1/miss",
        "topcoder1/miss-a",
        "topcoder1/miss-case",
        "topcoder1/missing",
        "topcoder1/my-attaxion-tool",
        "topcoder1/nocontents",
        "topcoder1/nocontext",
        "topcoder1/nofile",
        "topcoder1/nolist",
        "topcoder1/nolisting",
        "topcoder1/norules",
        "topcoder1/notafile",
        "topcoder1/notbase64",
        "topcoder1/notype",
        "topcoder1/noworkflows",
        "topcoder1/nullpage-",
        "topcoder1/numcontext",
        "topcoder1/numtype",
        "topcoder1/objectcontext",
        "topcoder1/objectlist",
        "topcoder1/oddlisting",
        "topcoder1/oddroot",
        "topcoder1/oddrules",
        "topcoder1/oddrules2",
        "topcoder1/offline",
        "topcoder1/ok-a",
        "topcoder1/ok-b",
        "topcoder1/ok-c",
        "topcoder1/onebadrule",
        "topcoder1/only1-d",
        "topcoder1/onlybaddate",
        "topcoder1/other",
        "topcoder1/pagebytes",
        "topcoder1/phantom",
        "topcoder1/plainci",
        "topcoder1/producer-on-",
        "topcoder1/producer-on-main",
        "topcoder1/producer-on-release",
        "topcoder1/relfail",
        "topcoder1/rule",
        "topcoder1/rules101",
        "topcoder1/rules31",
        "topcoder1/rulesetonly",
        "topcoder1/sent",
        "topcoder1/sent2",
        "topcoder1/sent3",
        "topcoder1/shortb64",
        "topcoder1/stringcheck",
        "topcoder1/stringlist",
        "topcoder1/stringparams",
        "topcoder1/syntax-b",
        "topcoder1/unbound-a",
        "topcoder1/unencoded",
        "topcoder1/unreadable",
        "topcoder1/unreadable-name",
        "topcoder1/unreadable-ok",
        "topcoder1/variants",
        "topcoder1/warn-b",
        "topcoder1/weird-c",
        "whois-api-llc/asm-made-up",
        "whois-api-llc/bar",
        "whois-api-llc/devs",
        "whois-api-llc/elsewhere",
        "whois-api-llc/example-lib",
        "whois-api-llc/example-repo",
    }
)

# Lines the check lets through, each pinned by its path and the sha256 of the
# line with the whitespace around it removed. Every entry must still match a
# failing line, so a fixed line forces its entry out.
#
# The merge-policy transport probe compares its staging target by name with the
# repository it runs in, so taking the name out changes what the probe checks.
# Remove this entry when the probe is pinned by repository ID alone.
EXEMPT_LINES = frozenset(
    {
        (
            ".github/scripts/merge-policy-transport-probe.mjs",
            "f910430ea1c42ba83fe0d9fb5964d732158c80e0806a7a756fa878314b1c6e4b",
        ),
    }
)

CHECK = (
    "an owner/repo reference to a repository that is neither public nor a "
    "made-up example, or escapes that cannot be read"
)

# How many layers of escapes a line may hold. No real text comes near it, and
# reading any depth would take time that grows with the square of the line's
# length.
MAX_PASSES = 10

# A backslash, built so that no line of this file holds an escape sequence.
BACKSLASH = chr(92)
BACKSLASH_ESCAPE = re.escape(BACKSLASH) + (
    "(?:u([0-9a-fA-F]{4})|u[{]([0-9a-fA-F]{1,6})[}]|U([0-9a-fA-F]{8})"
    "|x([0-9a-fA-F]{2})|([-./_]))"
)
ESCAPE = re.compile(BACKSLASH_ESCAPE)
NAME_CHAR = "[A-Za-z0-9._-]"
# Not right after a character that makes a longer owner's name, unless that is
# the letter of a source string's escape (a newline's `n`, a pattern's `b`).
OWNER = (
    "(?:(?<![A-Za-z0-9-])|(?<=" + re.escape(BACKSLASH) + "[0abfnrtv]))"
    "(topcoder1|whois-api-llc)/"
)
# A reference in a decoded line; and one as written, whose repository part
# may hold escapes.
REFERENCE = re.compile(OWNER + "(" + NAME_CHAR + "+)", re.IGNORECASE)
WRITTEN_REFERENCE = re.compile(
    OWNER
    + "((?:"
    + NAME_CHAR
    + "|%[0-9A-Fa-f]{2}|&#?[A-Za-z0-9]+;|"
    + BACKSLASH_ESCAPE
    + ")+)",
    re.IGNORECASE,
)
LEADING_NAME = re.compile(NAME_CHAR + "*")
ALLOWED = PUBLIC_REPOS | SYNTHETIC_REPOS


def sha256(text):
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def decode_escape(match):
    code = next((group for group in match.groups()[:4] if group), None)
    if code is None:  # a backslash before punctuation stands for it
        return match.group(5)
    value = int(code, 16)
    return chr(value) if value <= 0x10FFFF else match.group(0)


def decoded(text):
    """`text` with its percent escapes, HTML character references and
    backslash escapes decoded, again until nothing changes; None when that
    cannot be done: it still changes after MAX_PASSES, or a character's number
    has more digits than Python reads. Raising would print the text in a
    public log."""
    for _ in range(MAX_PASSES + 1):
        try:
            step = ESCAPE.sub(decode_escape, html.unescape(unquote(text)))
        except ValueError:
            return None
        if step == text:
            return text
        text = step
    return None


def opening_underscores(text, start):
    """How many underscores right before `start` can open Markdown emphasis,
    which closes with as many after the name. One after a backslash is a
    plain character and opens none."""
    before = text[:start]
    rest = before.rstrip("_")
    opening = len(before) - len(rest)
    return opening - 1 if opening and rest.endswith(BACKSLASH) else opening


def disallowed(owner, repo, emphasis):
    if repo is None:  # its escapes cannot be read
        return True
    repo = LEADING_NAME.match(repo).group(0).rstrip(".")
    closing = len(repo) - len(repo.rstrip("_"))
    repo = repo[: len(repo) - min(closing, emphasis)].rstrip(".")
    if repo.lower().endswith(".git"):
        repo = repo[: -len(".git")]
    if repo.lower().endswith(".wiki"):  # a repository's wiki
        repo = repo[: -len(".wiki")]
    # Nothing is left of an ellipsis or a pattern's `.*`: no name was given.
    return bool(repo) and f"{owner}/{repo}".lower() not in ALLOWED


def names_a_disallowed_repo(line):
    """Whether `line` refers to an owner's repository not in ALLOWED, read as
    written (escapes inside a repository part decoded) or decoded whole, or
    holds escapes that cannot be read."""
    whole = decoded(line)
    if whole is None:
        return True
    as_written = (
        disallowed(
            m.group(1), decoded(m.group(2)), opening_underscores(line, m.start())
        )
        for m in WRITTEN_REFERENCE.finditer(line)
    )
    decoded_whole = (
        disallowed(m.group(1), m.group(2), opening_underscores(whole, m.start()))
        for m in REFERENCE.finditer(whole)
    )
    return any(as_written) or any(decoded_whole)


def findings(display, text, exempted):
    """`path:line: check` for each failing line; line 0 is the path itself.

    An exempt line is skipped once and recorded in `exempted`; a second copy
    of it in the same file is a finding like any other line."""
    found = []
    for number, line in enumerate([display, *text.split("\n")]):
        if not names_a_disallowed_repo(line):
            continue
        key = (display, sha256(line.strip()))
        if number and key in EXEMPT_LINES and key not in exempted:
            exempted.add(key)
            continue
        found.append(f"{display}:{number}: {CHECK}")
    return found


def file_texts(path):
    """The texts a tracked file is checked as."""
    if path.is_symlink():
        return [shown(os.readlink(path))]
    data = path.read_bytes()
    if bytes(1) not in data:
        return [data.decode("utf-8", errors="replace")]
    return [
        # As spaces, NUL bytes keep a NUL-separated field apart from the words
        # around it.
        data.replace(bytes(1), b" ").decode("utf-8", errors="replace"),
        # From every offset: inside a binary file, text can start at any byte.
        # The added NULs keep a name at the end of the file whole.
        *(
            (data + bytes(width))[offset:].decode(
                f"utf-{8 * width}-{order}", errors="replace"
            )
            for width in (2, 4)
            for order in ("le", "be")
            for offset in range(width)
        ),
    ]


def texts_findings(display, texts, exempted):
    found = []
    for text in texts:
        found += [f for f in findings(display, text, exempted) if f not in found]
    return found


def file_findings(path, display, exempted):
    return texts_findings(display, file_texts(path), exempted)


def listed_names(listing):
    """The names in `git ls-files -z` output, as the file system takes them."""
    return [os.fsdecode(raw) for raw in listing.split(bytes(1)) if raw]


def shown(name):
    """A name from the file system as text: bytes that are not UTF-8 become
    U+FFFD, so it can be printed and hashed."""
    return name.encode("utf-8", "surrogateescape").decode("utf-8", "replace")


def tracked_files():
    listing = subprocess.run(
        ["git", "-C", str(ROOT), "ls-files", "-z"],
        capture_output=True,
        check=True,
    ).stdout
    return listed_names(listing)


@pytest.fixture(scope="module")
def tree():
    files = tracked_files()
    exempted = set()
    found = []
    lines = 0
    for name in files:
        path = ROOT / name
        if path.is_symlink() or path.is_file():
            texts = file_texts(path)
        else:  # deleted from the working tree: only its path is checked
            texts = [""]
        lines += sum(text.count("\n") for text in texts)
        found += texts_findings(shown(name), texts, exempted)
    return files, found, exempted, lines


def test_the_scan_reads_the_whole_tree(tree):
    files, _, _, lines = tree
    # Positive controls: a listing that came back short would pass every
    # check below by reading nothing.
    assert ".github/workflows/claude-author-automerge.yml" in files
    assert "selftest/risk_patterns_corpus.txt" in files
    assert len(files) > 150, f"git ls-files listed only {len(files)} files"
    # ...and one that read paths but no content would too.
    assert lines > 50 * len(files), f"read only {lines} lines"


def test_no_tracked_file_names_a_private_repository(tree):
    _, found, _, _ = tree
    assert not found, (
        "a tracked file names a private repository, or one that no list here "
        "holds; reword it, use a made-up name, or list a public repository "
        "(see this file's docstring):\n" + "\n".join(found)
    )


def test_every_exempt_line_is_still_needed(tree):
    _, _, exempted, _ = tree
    stale = sorted(path for path, _ in EXEMPT_LINES - exempted)
    assert not stale, (
        "an EXEMPT_LINES entry matches no failing line any more; remove it: "
        + ", ".join(stale)
    )


# The owners and an unlisted repository, built from pieces wherever a control
# spells a reference this file must not hold as text: the tree test reads this
# file too.
TC1 = "topcoder" + "1"
WAL = "whois-api-" + "llc"
UNLISTED = "not-a-listed-" + "repo"


def test_an_unlisted_reference_is_found_in_a_file(tmp_path):
    lines = [
        f"see {TC1}/{UNLISTED}#12 for details",
        f"{WAL.upper()}/{UNLISTED}.git",
        "topcoder1/ci-workflows and whois-api-llc/example-repo",  # allowed
        "selftest/test_no_private_repo_names.py",  # an ordinary line
        f"x{TC1}/{UNLISTED}",  # a longer owner's name: not a reference
        f"topcoder1/ci-workflows, then {TC1}/{UNLISTED}",  # every one is read
    ]
    path = tmp_path / "sample.txt"
    path.write_text("\n".join(lines) + "\n", encoding="utf-8")
    exempted = set()
    assert file_findings(path, "sample.txt", exempted) == [
        f"sample.txt:1: {CHECK}",
        f"sample.txt:2: {CHECK}",
        f"sample.txt:6: {CHECK}",
    ]
    assert exempted == set()


@pytest.mark.parametrize(
    "line",
    [
        f"{TC1}/{UNLISTED}",
        f"see https://github.com/{TC1}/{UNLISTED}/pull/3",
        f"_{TC1}/{UNLISTED}_",  # Markdown emphasis
        f"__{TC1}/{UNLISTED}__",
        f".{TC1}/{UNLISTED}",
        f"{TC1}/example-repo_",  # a listed name with a suffix is another name
        f"{TC1}/not%2Da-listed-repo",  # an escape inside an unlisted name
        f"{TC1}%2F{UNLISTED}",  # percent-encoded, as in a query string
        f"{TC1}%252F{UNLISTED}",  # encoded twice
        f"{TC1}&#x2F;{UNLISTED}",  # HTML character references
        f"{TC1}&#47;{UNLISTED}",
        f"{TC1}&percnt;2F{UNLISTED}",  # HTML, then percent
        f"&#45;{TC1}/{UNLISTED}",  # decoding the whole line hides the owner
        f"{TC1}{BACKSLASH}/{UNLISTED}",  # a JSON-escaped slash
        f"{TC1}{BACKSLASH}u002f{UNLISTED}",
        f"{TC1}{BACKSLASH}x2f{UNLISTED}",
        f"{TC1}{BACKSLASH}u{{2f}}{UNLISTED}",  # JavaScript's braced form
        f"{TC1}{BACKSLASH}U0000002f{UNLISTED}",  # Python's eight-digit form
        f"_{TC1}/example-repo__",  # emphasis closes once; one `_` is the name's
        f"https://github.com/{TC1}/{UNLISTED}.wiki.git",  # its wiki
        f"{TC1}/foo{BACKSLASH}_{UNLISTED}",  # Markdown's escaped underscore
        f"{BACKSLASH}_{TC1}/example-repo_",  # ...which opens no emphasis
        f"{TC1}/example-repo{BACKSLASH}.{UNLISTED}",  # an escaped dot
        f"{TC1.upper()}%2F{UNLISTED}",  # any case, decoded or not
        f"{BACKSLASH}Uffffffff {TC1}/{UNLISTED}",  # beyond any code point
        # Right after a source string's escape, whose letter is not the owner's.
        f"{TC1}/foo{BACKSLASH}n{TC1}/{UNLISTED}",
        f"id{BACKSLASH}t{WAL}/{UNLISTED}",
        f"{BACKSLASH}r{TC1}/{UNLISTED}",
        f"{BACKSLASH}0{TC1}/{UNLISTED}",
        f"{BACKSLASH}b{TC1}/{UNLISTED}{BACKSLASH}b",  # a pattern's word boundary
        f"{TC1}/.{UNLISTED}",  # a name may start with a dot
    ],
)
def test_an_unlisted_reference_fails_in_any_form(line):
    assert findings("sample.txt", line, set()) == [f"sample.txt:1: {CHECK}"]


@pytest.mark.parametrize(
    "line",
    [
        "topcoder1/ci-workflows.git",
        "https://github.com/topcoder1/ci-workflows/pull/1",
        "uses: topcoder1/ci-workflows/.github/workflows/lint.yml@main",
        "Topcoder1/CI-Workflows.",
        "whois-api-llc/example-repo#12",
        "?repo=topcoder1%2Fci-workflows&ref=main",
        "_topcoder1/ci-workflows_",  # Markdown emphasis
        "https://github.com/topcoder1/ci-workflows.wiki.git",  # its wiki
        "__topcoder1/ci-workflows__",
        "_topcoder1/ci-workflows_.",
        "https://github.com/topcoder1/ci%2Dworkflows",  # an escape inside a name
        "topcoder1/ci&#45;workflows",
        "topcoder1&#x2F;ci-workflows",
        f"{TC1}/ci{BACKSLASH}x2dworkflows",
        f"{TC1}{BACKSLASH}/ci-workflows",
        f"{TC1}/ci{BACKSLASH}-workflows",  # Markdown's escaped hyphen
        f"{BACKSLASH}_{TC1}/ci-workflows",  # an escaped underscore before it
        f"{BACKSLASH}__{TC1}/ci-workflows_",  # ...and emphasis after that one
        f"x-{TC1}/{UNLISTED}",  # a longer owner's name: not a reference
        f"9{TC1}/{UNLISTED}",
        f"not{TC1}/{UNLISTED}",  # its `t` is no escape's without a backslash
        "topcoder1/ci-workflows.GIT",
        "_topcoder1/ci-workflows._",
        f"a{BACKSLASH}ntopcoder1/ci-workflows{BACKSLASH}n",  # after an escape
        # No name follows the slash.
        f"every repository under {TC1}/.",
        f"{TC1}/...",
        f"grep '{TC1}/.*'",
    ],
)
def test_an_allowed_reference_passes_in_any_form(line):
    assert findings("sample.txt", line, set()) == []


def test_escapes_that_cannot_be_read_fail():
    def nested(name, layers):  # a slash, percent-encoded `layers` times
        return f"{TC1}/{name}%" + "25" * (layers - 1) + "2Fpulls"

    assert findings("sample.txt", nested("ci-workflows", MAX_PASSES), set()) == []
    for line in (
        nested(UNLISTED, MAX_PASSES),
        nested("ci-workflows", MAX_PASSES + 1),  # unread, so not let through
        "%" + "25" * MAX_PASSES + "2F",  # with no owner in sight either
        "&#" + "1" * 5000 + ";",  # more digits than Python turns into a number
    ):
        assert findings("sample.txt", line, set()) == [f"sample.txt:1: {CHECK}"]


def test_a_file_with_a_nul_byte_is_read_in_every_view(tmp_path):
    reference = f"{TC1}/{UNLISTED}"
    cjk = chr(0x4E00)  # its UTF-16 code units each hold a NUL and an `N`
    files = {
        "utf16.txt": f"{reference}\n".encode("utf-16"),
        "utf16-cjk.txt": f"{cjk}{reference}\n".encode("utf-16"),
        "utf16be-cjk.txt": f"{cjk}{reference}\n".encode("utf-16-be"),
        "utf32-cjk.txt": f"{cjk}{reference}\n".encode("utf-32"),
        "utf32be-cjk.txt": f"{cjk}{reference}\n".encode("utf-32-be"),
        "blob.bin": bytes([0x89])
        + b"PNG"
        + bytes(2)
        + f" {reference} ".encode()
        + bytes(1),
        # A NUL-separated field, as in image or archive metadata.
        "metadata.bin": b"Comment" + bytes(1) + reference.encode() + bytes(1),
        # UTF-16 from an odd offset, in a file of odd length.
        "odd.bin": b"#" + reference.encode("utf-16-le"),
    }
    # UTF-16 or UTF-32 from any offset, right after a wide character.
    for encoding in ("utf-16-le", "utf-16-be", "utf-32-le", "utf-32-be"):
        for offset in range(4):
            files[f"{encoding}-from-{offset}.bin"] = b"#" * offset + (
                f"{cjk}{reference}".encode(encoding)
            )
    for name, data in files.items():
        assert bytes(1) in data
        path = tmp_path / name
        path.write_bytes(data)
        assert file_findings(path, name, set()) == [f"{name}:1: {CHECK}"], name


def test_what_follows_an_allowed_name_in_a_binary_file_is_not_its_own(tmp_path):
    allowed = "whois-api-llc/example-repo"
    cjk = chr(0x4E00)
    files = {
        # The next field of NUL-separated metadata.
        "metadata.bin": allowed.encode() + bytes(1) + b"Comment" + bytes(1),
        # A wide character, one of whose bytes is an `N`.
        "utf16.txt": f"{allowed}{cjk}".encode("utf-16-le"),
        "utf32.txt": f"{allowed}{cjk}".encode("utf-32-le"),
    }
    for name, data in files.items():
        path = tmp_path / name
        path.write_bytes(data)
        assert file_findings(path, name, set()) == [], name


def test_a_wide_file_may_end_right_after_an_allowed_name(tmp_path):
    # Read one byte off, the name must not lose its last letter: a name cut
    # short is on no list.
    for encoding in ("utf-16-le", "utf-16-be", "utf-32-le", "utf-32-be"):
        path = tmp_path / f"{encoding}.txt"
        path.write_bytes("whois-api-llc/example-repo".encode(encoding))
        assert file_findings(path, path.name, set()) == [], encoding


def test_a_file_that_is_not_utf8_is_read(tmp_path):
    # A crash here would print the file's text in a public log.
    path = tmp_path / "latin1.txt"
    path.write_bytes(b"caf" + bytes([0xE9]) + f" {TC1}/{UNLISTED}".encode())
    assert file_findings(path, "latin1.txt", set()) == [f"latin1.txt:1: {CHECK}"]


def test_a_file_name_that_is_not_utf8_is_listed_and_shown():
    raw = b"caf" + bytes([0xE9]) + b".txt"
    names = listed_names(b"a.txt" + bytes(1) + raw + bytes(1))
    assert names[0] == "a.txt" and len(names) == 2
    assert os.fsencode(names[1]) == raw  # the file system still finds it
    assert shown(names[1]) == "caf" + chr(0xFFFD) + ".txt"


def test_a_symlink_is_read_by_the_target_it_names(tmp_path):
    link = tmp_path / "link"
    link.symlink_to(f"vendor/{TC1}/{UNLISTED}/missing.txt")
    assert not link.exists()  # a broken link: there is no target to read
    assert file_findings(link, "link", set()) == [f"link:1: {CHECK}"]


def test_a_symlink_target_that_is_not_utf8_is_read(tmp_path):
    # A crash here would print the target in a public log.
    target = b"caf" + bytes([0xE9]) + f"/{TC1}/{UNLISTED}".encode()
    link = tmp_path / "link"
    link.symlink_to(os.fsdecode(target))
    assert os.readlink(os.fsencode(link)) == target
    assert file_findings(link, "link", set()) == [f"link:1: {CHECK}"]


def test_an_exempt_line_is_exempt_once(monkeypatch):
    line = f"see {TC1}/{UNLISTED}"
    key = ("sample.txt", sha256(line))
    monkeypatch.setitem(globals(), "EXEMPT_LINES", frozenset({key}))
    exempted = set()
    text = f"{line}\nnothing\n{line}\n"
    assert findings("sample.txt", text, exempted) == [f"sample.txt:3: {CHECK}"]
    assert exempted == {key}


def test_a_path_is_never_exempt(monkeypatch):
    name = f"vendor/{TC1}/{UNLISTED}.txt"
    monkeypatch.setitem(globals(), "EXEMPT_LINES", frozenset({(name, sha256(name))}))
    exempted = set()
    assert findings(name, "nothing", exempted) == [f"{name}:0: {CHECK}"]
    assert exempted == set()


def test_a_path_is_checked_like_a_line(tmp_path):
    name = f"vendor/{TC1}/{UNLISTED}/notes.txt"
    path = tmp_path / "notes.txt"
    path.write_text("nothing to see\n", encoding="utf-8")
    assert file_findings(path, name, set()) == [f"{name}:0: {CHECK}"]
