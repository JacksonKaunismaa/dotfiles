#!/bin/bash
# PreToolUse hook for Bash: BLOCK unquarantined package install commands
# Exit 2 = block the command (message on stderr). Exit 0 = allow.
set -euo pipefail

# Fast path (runs on every Bash call, so it starts one process: jq). It may only ever
# answer "allow silently", and only when no check below could fire: the command lacks
# every literal those checks need. Anything else (odd JSON, invalid UTF-8, NUL, a
# non-string command, a possible match) falls through to the full checks, unchanged.
# Read stdin with the read builtin; status 0 means it stopped at a NUL byte, which
# python's json.load always rejects, so the full checks would allow silently.
raw=""
if IFS= read -r -d '' raw 2>/dev/null; then
    while IFS= read -r -d '' _; do :; done
    exit 0
fi
fast=yes
# echo becomes xpg-style (expands \x70 etc.) in posix mode; exported functions could
# shadow the tools below. In either case the literal pre-check proves nothing.
if [[ -o posix ]] || shopt -q xpg_echo || [[ -z "$raw" ]] || (( ${#raw} > 100000 )); then
    fast=no
fi
for f in echo cat sed grep python3 jq; do
    if declare -F "$f" >/dev/null; then fast=no; fi
done
# jq answers through its exit status (-e: 0 only when it prints true): a $(...) capture
# would cost bash 3.2 an extra fork.
# U+0130/U+0131 fold to i under some grep -i locales; U+FFFD marks invalid UTF-8.
if [[ "$fast" == yes ]] && jq -ne --arg raw "$raw" '
        def may_match:
            (explode | map(if . == 304 or . == 305 then 105
                           elif . >= 65 and . <= 90 then . + 32 else . end)
                     | implode | contains("pip"))
            or contains("--break-system-packages") or contains("setup.py")
            or contains("easy_install") or contains("cargo")
            or (contains("go") and contains("get"));
        if ($raw | explode | any(. == 65533)) then false
        else try (
            $raw | fromjson
            | (if has("tool_input") then .tool_input elif has("input") then .input else {} end)
            | (if has("command") then .command else "" end)
            | type == "string" and (explode | any(. == 0 or . == 65533) | not)
              and (split("\\\n") | join("") | may_match | not)
        ) catch false end' >/dev/null 2>&1; then
    exit 0
fi

hook_input() { if [[ -n "$raw" ]]; then printf '%s' "$raw"; else cat; fi; }

# Invalid UTF-8 is replaced rather than rejected, and a backslash-newline joins the lines as the
# shell would, so neither can hide a match from the checks below.
COMMAND=$(hook_input | python3 -c '
import json, sys
d = json.loads(sys.stdin.buffer.read().decode("utf-8", "replace"))
c = d.get("tool_input", d.get("input", {})).get("command", "")
sys.stdout.buffer.write(c.replace("\\\n", "").encode("utf-8", "replace"))' 2>/dev/null || echo "")

# Strip comments to prevent bypass via "pip install evil  # uv pip install"
# (Here-strings, not `echo | grep -q`: under pipefail that pipe reports "no match" when grep finds
# one early in more than 64 KB of text and exits before echo has finished writing.)
STRIPPED=$(sed "s/#[^'\"]*$//" <<<"$COMMAND")

MSG="Use 'uv pip install' or 'uv add' instead, as a defence against supply chain attacks that steal credentials. Do not attempt to bypass this. If you need a package: (1) look for an existing venv or pyproject.toml in the project, (2) activate it or create one with 'uv venv', (3) use 'uv pip install' to install, (4) if uv is not available, stop and tell the user."

# === BLOCK: --break-system-packages ===
if grep -qF -- '--break-system-packages' <<<"$STRIPPED"; then
    echo "BLOCKED: --break-system-packages is not allowed. $MSG" >&2
    exit 2
fi

# === BLOCK: Any raw pip install (not through uv) ===
if grep -qiE 'pip3?\s+install' <<<"$STRIPPED"; then
    if grep -qE '\buv\s+pip\s+install' <<<"$STRIPPED"; then
        REMAINING=$(sed -E 's/uv[[:space:]]+pip3?[[:space:]]+install//g' <<<"$STRIPPED")
        if grep -qiE 'pip3?\s+install' <<<"$REMAINING"; then
            echo "BLOCKED: Raw pip install is not allowed. $MSG" >&2
            exit 2
        fi
        exit 0
    fi
    echo "BLOCKED: Raw pip install is not allowed. $MSG" >&2
    exit 2
fi

# === BLOCK: pip.main() / pip._internal ===
if grep -qE "pip\.main|pip._internal" <<<"$STRIPPED"; then
    echo "BLOCKED: Direct pip API call is not allowed. $MSG" >&2
    exit 2
fi

# === BLOCK: pip download --no-binary / pip wheel (run setup.py) ===
if grep -qE 'pip3?\s+(download.*--no-binary|wheel\b)' <<<"$STRIPPED"; then
    echo "BLOCKED: This command executes arbitrary setup.py code. $MSG" >&2
    exit 2
fi

# === BLOCK: setup.py install / easy_install ===
if grep -qE 'setup\.py\s+install|easy_install\s' <<<"$STRIPPED"; then
    echo "BLOCKED: setup.py install is not allowed. Use 'uv pip install .' or 'uv pip install -e .' instead." >&2
    exit 2
fi

# === WARN: cargo update / cargo add (pulls new unquarantined versions) ===
if grep -qE '\bcargo\s+(update|add)\b' <<<"$STRIPPED"; then
    echo "WARN: This pulls new dependency versions. Run 'cargo cooldown build' afterward to reject any recently-published crates, as a defence against supply chain attacks." >&2
    exit 0
fi

# === WARN: go get -u ===
if grep -qE '\bgo\s+get\s+(-u|\.\.\.)\b' <<<"$STRIPPED"; then
    echo "WARN: No supply chain quarantine exists for Go. Review what changed in go.sum after this — compromised packages may be pulled." >&2
    exit 0
fi

exit 0
