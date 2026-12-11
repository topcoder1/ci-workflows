"""selftest/claude_args.py reads claude_args as claude-code-action does, and
refuses the text it cannot read the same way.

The cases are the ways a raw reading went wrong (a comment line still counted,
apostrophes in comment lines hid the live lines between them, a second
occurrence or value of a flag went unread), the rules the action follows
(base-action/src/parse-sdk-options.ts, src/modes/agent/index.ts and
src/modes/agent/parse-tools.ts at the pinned v1.0.290, with shell-quote 1.8.4),
and the text on which shlex and shell-quote part ways.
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
        ("--model m\n  # an indented comment line\n", ["--model", "m"]),
        # The action drops comment lines before it splits the rest, so their
        # apostrophes quote nothing.
        (
            "--model m\n# don't\n--add-dir /x\n# it's\n",
            ["--model", "m", "--add-dir", "/x"],
        ),
        # A comment line after the first may hold anything.
        ("--model m\n# C:\\ $HOME \u00a0 \u2014\n--x y", ["--model", "m", "--x", "y"]),
        # A # in quotes is text.
        (
            '--json-schema \'{"a": "#"}\' --x "a#b"',
            ["--json-schema", '{"a": "#"}', "--x", "a#b"],
        ),
        # An expression the lanes use, which GitHub renders to one plain word,
        # also as the .sh selftests pass it, with its spaces taken out.
        (
            '--settings "${{ runner.temp }}/s.json"',
            ["--settings", "${{ runner.temp }}/s.json"],
        ),
        ("--max-turns ${{inputs.max_turns}}", ["--max-turns", "${{inputs.max_turns}}"]),
        ("", []),
    ],
)
def test_claude_words_drops_comment_lines_before_it_splits(claude_args, words):
    assert claude_words(claude_args) == words


@pytest.mark.parametrize(
    "claude_args, refusal",
    [
        # shell-quote reads no word after a # that follows a word, on any later
        # line either; inside a word too.
        ("--max-turns 3  # cap\n--disallowedTools Bash", "a # inside a line"),
        ("--max-turns 3 #cap", "a # inside a line"),
        ("--model m#x", "a # inside a line"),
        ('--allowedTools "Read"# note', "a # inside a line"),
        # The action puts its own flags in front of the first line, on that line,
        # so a comment there is a # after a word.
        ("# the review model's flags\n--model m", "first line"),
        ("  # indented\n--model m", "first line"),
        # shell-quote reads a backslash before a line break as an empty word,
        # which clears the flag before it, and runs a double-quoted value that
        # ends in a backslash, an escaped one too, on to the next double quote.
        # So any backslash, even one both read alike.
        ('--disallowedTools \\\n"Task"', "backslash"),
        ('--append-system-prompt "C:\\\\" --disallowedTools "Bash"', "backslash"),
        ("--model m c\\#d", "backslash"),
        # It expands $NAME and ${NAME} to nothing.
        ("--permission${X}-mode bypassPermissions", r"a \$"),
        ('--allowedTools "mcp$X__y"', r"a \$"),
        # It ends a word at any whitespace JavaScript knows; shlex only at a space,
        # tab or line break. And a line JavaScript does not trim to a # is live.
        ("--verbose\u00a0--allowedTools x", "character"),
        ("--verbose\u2028--allowedTools x", "character"),
        ("--model m\n\ufeff# a comment to the action, not to shlex", "character"),
        ("--model m\n\x1c# a comment to Python, not to the action", "character"),
        # A bare -- can end the CLI's options ahead of the action's own flags.
        ("--model m -- --settings s", "a bare --"),
        # GitHub renders every ${{ }} expression, on a comment line too, before
        # the action reads claude_args, so an expression can split a flag, or
        # make a # or a line break, where the reader sees none. Only those the
        # lanes use, which render to one plain word, are read.
        ("--model m\n\"--permission${{ '' }}-mode\" bypassPermissions", "expression"),
        ("--model m\n--verbose ${{ '#' }}\n--settings s", "expression"),
        (
            "--model m\n"
            r"""# ${{ fromJSON('"\n--permission-mode bypassPermissions"') }}""",
            "expression",
        ),
        ("--model ${{ inputs.model }}", "expression"),
        ("--max-turns ${{ inputs.max_turns", "expression"),
        # GitHub joins the lines an expression spans, here a comment line and
        # the live line after it, which the action then drops whole.
        (
            "--model m\n# ${{ runner.temp\n}} --disallowedTools Bash",
            "spans a line break",
        ),
    ],
)
def test_claude_words_refuses_what_shell_quote_reads_differently(claude_args, refusal):
    with pytest.raises(ValueError, match=refusal):
        claude_words(claude_args)


@pytest.mark.parametrize(
    "claude_args, flag, values",
    [
        # Every occurrence of both spellings, the camelCase one first, as the
        # action merges them.
        (
            '--allowed-tools C\n--allowedTools "A,B"\n--allowedTools D',
            "--allowedTools",
            ["A,B", "D", "C"],
        ),
        # Every word up to the next flag, for a flag the action accumulates.
        ('--allowedTools "A" "B" --model m', "--allowedTools", ["A", "B"]),
        ("--add-dir /a /b", "--add-dir", ["/a", "/b"]),
        # One word for any other flag; each occurrence counts, and the action
        # keeps the last.
        ("--settings a extra --settings b", "--settings", ["a", "b"]),
        ("--permission-mode default", "--permissionMode", ["default"]),
        # Only live lines count.
        (
            '--model m\n# --allowedTools "Bash"\n--allowedTools "Read"',
            "--allowedTools",
            ["Read"],
        ),
        ("--model m", "--allowedTools", []),
        ("--allowedToolsX A", "--allowedTools", []),
        # A bare flag or a --flag=value word is another flag's business.
        ("--verbose --model=x --settings s", "--settings", ["s"]),
    ],
)
def test_flag_values_reads_every_occurrence_the_action_reads(claude_args, flag, values):
    assert flag_values(claude_args, flag) == values


@pytest.mark.parametrize(
    "claude_args, flag",
    [
        # A flag with no value: nothing after it, an empty word, or another flag.
        # The action sets it to null, which clears what it read before, the
        # values of an accumulating flag too.
        ('--disallowedTools "A"\n--disallowedTools', "--disallowedTools"),
        ('--disallowedTools "A"\n--disallowed-tools --model m', "--disallowedTools"),
        ('--allowedTools "" "Bash"', "--allowedTools"),
        ("--max-turns 3\n--max-turns", "--max-turns"),
        ("--settings --model m", "--settings"),
    ],
)
def test_flag_values_refuses_a_flag_with_no_value(claude_args, flag):
    with pytest.raises(ValueError, match="no value"):
        flag_values(claude_args, flag)


@pytest.mark.parametrize(
    "claude_args, flag",
    [
        ("--allowedTools=A", "--allowedTools"),
        ("--allowed-tools=A", "--allowedTools"),
        ("--disallowedTools=Bash X", "--disallowedTools"),
        ("--max-turns=3", "--max-turns"),
    ],
)
def test_flag_values_refuses_the_equals_form(claude_args, flag):
    # The action passes such a word to the CLI as it is, outside the flag it
    # builds, so what the CLI ends up with is not read here.
    with pytest.raises(ValueError, match="=value"):
        flag_values(claude_args, flag)


def test_tool_rules_split_the_joined_values_as_the_cli_does():
    # The action splits each value on commas, the SDK joins the pieces with
    # commas again, and the CLI ends a rule at a comma or a space outside
    # parentheses (RULE in src/modes/agent/parse-tools.ts).
    assert tool_rules(
        '--disallowedTools "Task, Bash,,Read(**/.git/**)" "Bash(git log --format=%h,%s:*)"'
        ' --disallowed-tools "X Y"',
        "--disallowedTools",
    ) == [
        "Task",
        "Bash",
        "Read(**/.git/**)",
        "Bash(git log --format=%h,%s:*)",
        "X",
        "Y",
    ]


def test_tool_rules_drop_a_repeated_allow_piece_as_the_action_does():
    assert tool_rules('--allowedTools "A,B" "A"', "--allowedTools") == ["A", "B"]
    assert tool_rules('--disallowedTools "A,B" "A"', "--disallowedTools") == [
        "A",
        "B",
        "A",
    ]


@pytest.mark.parametrize("value", ["Read\nBash(gh pr comment:*)", "Read\tBash(x)"])
def test_tool_rules_refuse_a_rule_with_a_tab_or_a_line_break(value):
    # The CLI's split is known for spaces and commas only.
    with pytest.raises(ValueError, match="a tab or a line break"):
        tool_rules(f'--allowedTools "{value}"', "--allowedTools")


@pytest.mark.parametrize("value", ["Bash(a(b),c)", "Bash(x", "x)"])
def test_tool_rules_refuse_a_rule_with_unmatched_parentheses(value):
    # The CLI closes a rule's parentheses at the first ), so these read as
    # other rules than they look.
    with pytest.raises(ValueError, match="parenthes"):
        tool_rules(f'--allowedTools "{value}"', "--allowedTools")
