#!/bin/bash
# Cheap gate in front of prefer-ripgrep.py (PreToolUse Bash), which sits next to this file and is
# run unchanged, by the same path, whenever it could do anything. Why: starting Python is slow
# and this hook runs on every Bash call of every session.
# Tests: claude-workbench scratch/hook-churn/ (compare.py, seq_compare.py, make_edge_python.py).
#
# prefer-ripgrep.py does something (prints, exits non-zero, or touches its counter file) only if
# the input is valid JSON and either a "command" value contains the text "grep", or the input's
# shape makes it crash (top level not an object, "tool_input"/"input" not an object, "command" not
# a string). On invalid JSON it exits 0 silently. So we skip Python only when the raw text proves
# none of that can happen: it starts with "{", no "command" string value contains "grep", every
# "tool_input"/"input"/"command" value has the right type, and no \u00XX escape could spell a
# letter of those names. Matching is bytewise (LC_ALL=C), restored before Python runs.
raw=
if IFS= read -r -d '' raw; then
    # A NUL byte: hand Python the exact bytes (read stopped at the NUL; cat passes the rest).
    { printf '%s\0' "$raw"; exec cat; } | exec "${0%/*}/prefer-ripgrep.py" "$@"
    exit
fi
had_lc=${LC_ALL+1} old_lc=${LC_ALL-}
LC_ALL=C
s='[[:space:]]*' str='"([^"\\]|\\.)*'
re_obj="^${s}[{]" re_esc='\\u00[2-7]'
re_bad="\"(tool_input|input)\"$s:${s}[^{[:space:]]|\"command\"$s:${s}[^\"[:space:]]"
re_hit="\"command\"$s:$s${str}grep"
if [[ $raw =~ $re_obj && ! $raw =~ $re_esc && ! $raw =~ $re_bad && ! $raw =~ $re_hit ]] &&
    type -P python3 >/dev/null; then
    exit 0
fi
if [[ $had_lc ]]; then LC_ALL=$old_lc; else unset LC_ALL; fi
# The here-string adds one trailing newline; json.load ignores whitespace, so Python can't tell.
exec "${0%/*}/prefer-ripgrep.py" "$@" <<<"$raw"
