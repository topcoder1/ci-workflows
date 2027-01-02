"""claude_args as claude-code-action reads it, for the selftests that pin it.

The review lanes give the Claude CLI their protections through the action's
`claude_args` input: the deny rules, the tool allowlist, the permission mode,
the redaction hook's settings file, the spend caps. A selftest that reads that
text another way than the action can pass while a protection is gone, so the
selftests that pin a flag read it here.

GitHub renders every ${{ }} expression in claude_args, on comment lines too,
before the action sees the text. claude-code-action at the pinned v1.0.290
(src/modes/agent/index.ts, base-action/src/parse-sdk-options.ts,
src/modes/agent/parse-tools.ts) then reads it in these steps:

1. it can put its own flags in front of the first line, on that line: an
   --mcp-config where the lane allows an MCP tool, as claude-review.yml does,
   and a --permission-mode auto where the action defaults to auto mode;
2. it drops every line whose first non-space character is # (stripShellComments);
3. it splits the rest into words with shell-quote 1.8.4, where an unquoted #
   anywhere else starts a comment that runs to the end of the whole text, not
   of its line: no word after it is read;
4. --allowedTools, --disallowedTools (and their kebab-case spellings), --add-dir
   and --mcp-config take every occurrence and every word up to the next word
   that starts with --. Any other flag takes the one word after it, and its
   last occurrence wins. A flag with no value (nothing after it, an empty word,
   or a word that starts with --) is null, which clears what it was given
   before, and a `--flag=value` word goes to the CLI as it is;
5. it splits each tool flag's values on commas; the SDK joins the pieces with
   commas again, and the CLI ends a rule at a comma or a space outside
   parentheses, where the first ) closes them.

shell-quote reads some text otherwise than Python's shlex: it ends a word at
any whitespace JavaScript knows, expands $NAME and ${NAME} to nothing, and
reads a backslash its own way (one before a line break is an empty word, and
a double-quoted value that ends in one runs on to the next double quote). The
reader refuses such text, an expression other than the few it knows to render
to one plain word (EXPRESSIONS), a comment as the first line, and a flag it is
asked for given with no value or as --flag=value, instead of guessing: a lane
writes claude_args without them.

Read raw, a commented-out line still counted (`# --disallowedTools "Bash"`), two
apostrophes in comment lines quoted the live lines between them out of sight,
and a second occurrence or a second value of a flag went unread.
"""

import re
import shlex

# ACCUMULATING_FLAGS in parse-sdk-options.ts.
ACCUMULATING = {
    "allowedTools",
    "allowed-tools",
    "disallowedTools",
    "disallowed-tools",
    "mcp-config",
    "add-dir",
}
# A rule as the CLI ends one: at a comma or a space outside parentheses, where
# the first ) closes them (RULE in src/modes/agent/parse-tools.ts).
RULE = re.compile(r"(?:\([^)]*\)?|[^ ,(])+")
# The ${{ }} expressions the lanes put in claude_args, each of which GitHub
# renders to one plain word: two number inputs, which the cost selftests pin as
# `type: number`, one of them with a floor, and a path. Any other expression can render to several words,
# a # or a line break, so add one here only if it cannot. Even one of these
# joins the lines it spans, so the reader refuses one that spans a line break.
# The one with the floor is written without spaces, so that shlex keeps it one word too.
EXPRESSIONS = {
    "inputs.max_turns",
    "inputs.max_turns>100&&inputs.max_turns||100",
    "inputs.max_budget_usd",
    "runner.temp",
}
EXPRESSION = re.compile(r"\$\{\{(.*?)\}\}", re.DOTALL)


def is_comment(line):
    # JavaScript's trim() takes more than a space or a tab off a line, so a
    # line this calls live may be a comment to the action, but not the reverse;
    # a live line holds no other whitespace (below).
    return line.lstrip(" \t").startswith("#")


def claude_words(claude_args):
    """The words the action reads from claude_args.

    Raises on text the action may read otherwise than shlex, which no lane
    needs: an expression it does not know, a comment as the first line, a #
    after a word, a character other than printable ASCII, a space or a tab on
    a live line, a backslash, a $ outside an expression, or a bare --."""
    for inner in EXPRESSION.findall(claude_args):
        if "\n" in inner:
            raise ValueError(
                "claude_args has an expression that spans a line break: GitHub joins the lines it "
                "spans as it renders it, so a line the reader takes as live can end up on a comment "
                "line, which the action drops whole. Write each expression on one line"
            )
        if inner.strip(" \t") not in EXPRESSIONS:
            expression = "${{" + inner + "}}"
            raise ValueError(
                f"claude_args has the expression {expression}: GitHub renders it before the action "
                "reads claude_args, comment lines included, so it can split a flag, or make a # or a "
                "line break, where the reader sees none. Use one that renders to one plain word "
                f"({', '.join(sorted(EXPRESSIONS))}), or add one to EXPRESSIONS"
            )
    if "${{" in EXPRESSION.sub("", claude_args):
        raise ValueError("claude_args has an expression with no closing }}: close it")
    lines = claude_args.split("\n")
    if is_comment(lines[0]):
        raise ValueError(
            "claude_args has a comment as its first line: the action can put its own flags in "
            "front of that line, on it (an --mcp-config, on a lane that allows an MCP tool), and "
            "then reads the # as one after a word, and no word after it. Start with a flag"
        )
    live = "\n".join(line for line in lines if not is_comment(line))
    for char in live:
        if char not in "\t\n" and not " " <= char <= "~":
            raise ValueError(
                f"claude_args has the character U+{ord(char):04X} on a live line, where the reader "
                "takes only printable ASCII, spaces and tabs: shell-quote, which the action splits it "
                "with, ends a word at any whitespace JavaScript knows, and the action drops a line "
                "that JavaScript trims to a #"
            )
    if "\\" in live:
        raise ValueError(
            "claude_args has a backslash on a live line, which the reader refuses wherever it "
            "stands: shell-quote, which the action splits it with, reads one before a line break "
            "as an empty word, which clears the flag before it, and runs a double-quoted value "
            "that ends in one on to the next double quote. Write it without one"
        )
    if "$" in EXPRESSION.sub("", live):
        raise ValueError(
            "claude_args has a $ outside an expression, which the reader refuses wherever it "
            "stands: shell-quote, which the action splits it with, expands $NAME and ${NAME} to "
            "nothing outside single quotes. Write it without one"
        )
    words = shlex.split(live)
    if shlex.split(live, comments=True) != words:
        raise ValueError(
            "claude_args has a # inside a line, and the action reads no word "
            "after it: put the comment on a line of its own"
        )
    if "--" in words:
        raise ValueError(
            "claude_args has a bare --, which can end the CLI's options ahead of "
            "the flags the action adds: drop it"
        )
    return words


def flag_values(claude_args, flag):
    """Every value claude_args gives a flag, in the order the action merges
    them: each `--flag value` of the spelling asked for, then each of its
    kebab-case spelling (--allowed-tools for --allowedTools), with every word up
    to the next flag for a flag the action accumulates. Ask for a tool flag by
    its camelCase spelling, so that both are read.

    Raises where the action reads the flag otherwise: given with no value,
    which clears what it was given before, or as --flag=value, which goes to
    the CLI as it is."""
    kebab = re.sub(r"[A-Z]", lambda m: "-" + m.group(0).lower(), flag)
    values = {flag: [], kebab: []}
    words = claude_words(claude_args)
    for at, word in enumerate(words):
        name, equals, _ = word.partition("=")
        if name not in values:
            continue
        if equals:
            raise ValueError(
                f"claude_args writes {word!r}: the action passes a --flag=value word to the CLI as "
                f"it is, outside the {name} it builds. Write `{name} value`"
            )
        following = []
        for value in words[at + 1 :]:
            if value.startswith("--"):
                break
            following.append(value)
        if not following or not following[0]:
            raise ValueError(
                f"claude_args gives {name} no value: the action reads that as null, which clears "
                "what the flag was given before. Give it one, or drop it"
            )
        values[name] += following if name[2:] in ACCUMULATING else following[:1]
    return values[flag] + (values[kebab] if kebab != flag else [])


def tool_rules(claude_args, flag):
    """Every rule claude_args gives a tool flag (--allowedTools or
    --disallowedTools) as the CLI receives them: the action splits each value
    on commas, drops empty pieces (and an allow piece given before), and the
    CLI splits the pieces, joined with commas, at a comma or a space outside
    parentheses.

    Raises on a rule the CLI reads otherwise than it shows: one with
    unmatched parentheses, which the first ) closes, or with a tab or a line
    break in it."""
    pieces = [
        piece.strip()
        for value in flag_values(claude_args, flag)
        for piece in value.split(",")
        if piece.strip()
    ]
    if flag in ("--allowedTools", "--allowed-tools"):
        pieces = list(dict.fromkeys(pieces))
    rules = RULE.findall(",".join(pieces))
    for rule in rules:
        if rule.count("(") != rule.count(")"):
            raise ValueError(
                f"claude_args gives {flag} the rule {rule!r}, whose parentheses do not match: the "
                "CLI closes them at the first ), so it reads other rules than the text shows"
            )
        if "\t" in rule or "\n" in rule:
            raise ValueError(
                f"claude_args gives {flag} the rule {rule!r}, with a tab or a line break in it: "
                "write one rule per comma"
            )
    return rules
