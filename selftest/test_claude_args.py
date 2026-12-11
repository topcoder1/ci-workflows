"""selftest/claude_args.py reads claude_args as claude-code-action does.

The cases are the ways a raw reading went wrong (a comment line still counted,
apostrophes in comment lines hid the live lines between them, a second
occurrence or value of a flag went unread) and the rules the action follows,
from base-action/src/parse-sdk-options.ts at the pinned v1.0.290 and
shell-quote 1.8.4, which it splits claude_args with.
"""

import pytest

from selftest.claude_args import claude_words, flag_values, tool_rules


@pytest.mark.parametrize(
    "claude_args, words",
    [
        (
            "--model m\n# --disallowedTools Bash\n--max-turns 3",
            ["--model", "m", "--max-turns", "3"],
        ),
        ("  # an indented comment line\n--model m\n", ["--model", "m"]),
        # The action drops comment lines before it splits the rest, so their
        # apostrophes quote nothing.
        ("# don't\n--add-dir /x\n# it's\n", ["--add-dir", "/x"]),
        # A # in quotes or after a backslash is text.
        (
            '--json-schema \'{"a": "#"}\' --x "a#b" c\\#d',
            ["--json-schema", '{"a": "#"}', "--x", "a#b", "c#d"],
        ),
        ("", []),
    ],
)
def test_claude_words_drops_comment_lines_before_it_splits(claude_args, words):
    assert claude_words(claude_args) == words


@pytest.mark.parametrize(
    "claude_args",
    [
        "--max-turns 3  # cap\n--disallowedTools Bash",
        "--max-turns 3 #cap",
        # shell-quote starts a comment at a # inside a word too.
        "--model m#x",
        '--allowedTools "Read"# note',
    ],
)
def test_claude_words_refuses_a_comment_after_a_word(claude_args):
    with pytest.raises(ValueError, match="a # inside a line"):
        claude_words(claude_args)


@pytest.mark.parametrize(
    "claude_args, flag, values",
    [
        # Every occurrence, in both spellings and both forms.
        (
            '--allowedTools "A,B"\n--allowed-tools C\n--allowedTools=D',
            "--allowedTools",
            ["A,B", "C", "D"],
        ),
        # Every word up to the next flag, for a flag the action accumulates.
        ('--allowedTools "A" "B" --model m', "--allowedTools", ["A", "B"]),
        ("--add-dir /a /b", "--add-dir", ["/a", "/b"]),
        # One word for any other flag; each occurrence counts, and the action
        # keeps the last.
        ("--settings a extra --settings=b", "--settings", ["a", "b"]),
        ("--permission-mode default", "--permissionMode", ["default"]),
        # A bare flag: nothing after it, an empty word, or another flag.
        ("--allowedTools", "--allowedTools", []),
        ('--allowedTools "" "Bash"', "--allowedTools", []),
        ("--settings --model m", "--settings", []),
        # Only live lines count.
        ('# --allowedTools "Bash"\n--allowedTools "Read"', "--allowedTools", ["Read"]),
        ("--model m", "--allowedTools", []),
        ("--allowedToolsX A", "--allowedTools", []),
    ],
)
def test_flag_values_reads_every_occurrence_the_action_reads(claude_args, flag, values):
    assert flag_values(claude_args, flag) == values


def test_tool_rules_split_each_value_on_commas():
    assert tool_rules(
        '--disallowedTools "Task, Bash,,Read(**/.git/**)" --disallowed-tools X',
        "--disallowedTools",
    ) == ["Task", "Bash", "Read(**/.git/**)", "X"]
