"""claude_args as claude-code-action reads it, for the selftests that pin it.

The review lanes give the Claude CLI their protections through the action's
`claude_args` input: the deny rules, the tool allowlist, the permission mode,
the redaction hook's settings file, the spend caps. A selftest that reads that
text another way than the action can pass while a protection is gone, so the
selftests that pin a flag read it here.

claude-code-action (parseClaudeArgsToExtraArgs and parseSdkOptions in
base-action/src/parse-sdk-options.ts, the same at the pinned v1.0.290 and at
v1.0.296) reads claude_args in three steps:

1. it drops every line whose first non-space character is # (stripShellComments);
2. it splits the rest into words with shell-quote (1.8.4; 1.9.0 in v1.0.296),
   where an unquoted # anywhere else starts a comment that runs to the end of
   the whole text, not of its line: no word after it is read;
3. --allowedTools, --disallowedTools (and their kebab-case spellings), --add-dir
   and --mcp-config take every occurrence and every word up to the next word
   that starts with --. Any other flag takes the one word after it, unless that
   word is empty or starts with --, and its last occurrence wins. A
   `--flag=value` word is passed on to the CLI as it is.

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


def claude_words(claude_args):
    """The words the action reads from claude_args.

    A # after a word on a live line raises instead: the action would read no
    word after it, on any later line either, which no lane means. A comment
    goes on a line of its own."""
    live = "\n".join(
        line for line in claude_args.split("\n") if not line.strip().startswith("#")
    )
    words = shlex.split(live)
    if shlex.split(live, comments=True) != words:
        raise ValueError(
            "claude_args has a # inside a line, and the action reads no word "
            "after it: put the comment on a line of its own"
        )
    return words


def flag_values(claude_args, flag):
    """Every value claude_args gives a flag, in order: from each `--flag value`
    (every word up to the next flag, for a flag the action accumulates) and
    each `--flag=value`. A camelCase flag such as --allowedTools matches its
    kebab-case spelling, --allowed-tools, too."""
    kebab = re.sub(r"[A-Z]", lambda m: "-" + m.group(0).lower(), flag)
    words = claude_words(claude_args)
    values = []
    for at, word in enumerate(words):
        name, equals, inline = word.partition("=")
        if name not in (flag, kebab):
            continue
        if equals:
            values.append(inline)
            continue
        following = []
        for value in words[at + 1 :]:
            if value.startswith("--"):
                break
            following.append(value)
        if following and following[0]:
            values += following if name[2:] in ACCUMULATING else following[:1]
    return values


def tool_rules(claude_args, flag):
    """Every rule claude_args gives a tool flag (--allowedTools or
    --disallowedTools), split on commas as the action splits them."""
    return [
        rule.strip()
        for value in flag_values(claude_args, flag)
        for rule in value.split(",")
        if rule.strip()
    ]
