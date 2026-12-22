#!/bin/bash
# Notify via ntfy when Claude Code task takes > threshold minutes
# Used by the Stop hook (a UserPromptSubmit registration is a no-op)
#
# On Stop: the turn's start and prompt come from the transcript — the start of the latest turn
# (local slash commands don't count as one; a background-task completion that wakes an idle
# session does, so a wake-up hours later isn't timed from the old prompt). Not from
# UserPromptSubmit: that fires when a message is QUEUED mid-turn, carries the running turn's
# prompt_id, and fires even for a message the user then withdraws — which once paired a
# withdrawn line with an unrelated reply and cut 11 min off the elapsed time.
# Extracts the last assistant message, summarizes via Haiku, sends one notification per turn.
# Falls back to truncated raw text if the API call fails.

THRESHOLD_MINS=20
# What the summarizer is asked for (it obeys a word limit far better than a
# character limit), what a too-long summary is shortened to, and the most the
# phone is ever sent.
SUMMARY_TARGET_WORDS=12     # measured 2026-11-29: 16 real replies -> 68-140 chars, none over
SUMMARY_TARGET_CHARS=140
SUMMARY_MAX_CHARS=170
# Summarizer: OPENROUTER_API_KEY (ntfy.conf) wins over ANTHROPIC_API_KEY.
OPENROUTER_MODEL="anthropic/claude-haiku-5.5"
ANTHROPIC_MODEL="claude-haiku-4-5-20251001"
TIMESTAMP_DIR="/tmp/claude-sessions"
CONF_FILE="$HOME/.claude/ntfy.conf"
LOG_FILE="$HOME/.claude/hooks/ntfy-debug.log"

mkdir -p "$TIMESTAMP_DIR"

# Cleanup old timestamp files (older than 7 days)
find "$TIMESTAMP_DIR" -type f -mtime +7 -delete 2>/dev/null

# Read hook input
INPUT=$(cat)
SESSION_ID=$(echo "$INPUT" | jq -r '.session_id // empty')
HOOK_EVENT=$(echo "$INPUT" | jq -r '.hook_event_name // empty')

[ -z "$SESSION_ID" ] && exit 0

TIMESTAMP_FILE="$TIMESTAMP_DIR/$SESSION_ID"

# Log every hook invocation
echo "$(date '+%Y-%m-%d %H:%M:%S') | event=$HOOK_EVENT | session=$SESSION_ID | pid=$$ | file=$TIMESTAMP_FILE" >> "$LOG_FILE"

if [ "$HOOK_EVENT" = "Stop" ]; then
    TRANSCRIPT=$(echo "$INPUT" | jq -r '.transcript_path // empty')
    if [ -z "$TRANSCRIPT" ] || [ ! -f "$TRANSCRIPT" ]; then
        echo "  -> no transcript (${TRANSCRIPT:-unset}), exiting" >> "$LOG_FILE"
        exit 0
    fi

    # Every transcript entry of a turn carries that turn's promptId; a turn's first user entry is
    # the message that opened it. From the newest 5000 promptId lines, take the first entry of each
    # consecutive promptId run, drop runs opened by a local slash command; the last one left is the
    # turn we're timing. A message or task completion delivered mid-turn shares the turn's promptId;
    # a withdrawn message never reaches the transcript.
    # grep/tail/jq only: this also runs on macOS (no tac, no GNU date).
    # Only the last 100 MB is read (transcripts reach 2 GB); fromjson? skips the line cut in half.
    TURN=$(tail -c 100000000 "$TRANSCRIPT" | grep -F '"promptId":"' | tail -n 5000 \
        | jq -cR 'fromjson? | select(.type == "user" and .promptId != null)
                 | {id: .promptId, ts: (.timestamp | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601),
                    text: (.message.content | if type == "string" then .
                           else ([.[]? | select(.type == "text") | .text] | join("\n")) end)}' 2>/dev/null \
        | jq -cs 'reduce .[] as $e ([]; if length > 0 and .[-1].id == $e.id then . else . + [$e] end)
                  | map(select(.text | (startswith("<local-command") or startswith("<command-name>")) | not))
                  | last // empty')
    if [ -z "$TURN" ]; then
        echo "  -> no prompt-opened turn in transcript, exiting" >> "$LOG_FILE"
        exit 0
    fi
    TURN_ID=$(echo "$TURN" | jq -r '.id')
    START_TIME=$(echo "$TURN" | jq -r '.ts')
    USER_PROMPT=$(echo "$TURN" | jq -r '.text')
    # A background-task completion isn't the user's request: no context for the summarizer.
    case "$USER_PROMPT" in '<task-notification>'*) USER_PROMPT="" ;; esac

    # One notification per turn: the state file holds the turn already notified for.
    if [ "$(jq -r '.notified_turn // empty' "$TIMESTAMP_FILE" 2>/dev/null)" = "$TURN_ID" ]; then
        echo "  -> already notified for turn $TURN_ID, exiting" >> "$LOG_FILE"
        exit 0
    fi

    NOW=$(date +%s)
    ELAPSED_SECS=$((NOW - START_TIME))
    ELAPSED_MINS=$((ELAPSED_SECS / 60))
    INPUT_KEYS=$(echo "$INPUT" | jq -r 'keys | join(", ")' 2>/dev/null)
    STOP_REASON=$(echo "$INPUT" | jq -r '.reason // empty')
    echo "  -> turn $TURN_ID started $START_TIME, now=$NOW, elapsed=${ELAPSED_MINS}m (${ELAPSED_SECS}s), reason=$STOP_REASON, input_keys=[$INPUT_KEYS]" >> "$LOG_FILE"
    echo "  -> turn prompt (${#USER_PROMPT} chars): ${USER_PROMPT:0:80}" >> "$LOG_FILE"

    # Log near-misses: 5-8 minutes = likely would have fired without timer reset
    if [ "$ELAPSED_MINS" -ge 5 ] && [ "$ELAPSED_MINS" -lt "$THRESHOLD_MINS" ]; then
        echo "  -> NEAR-MISS ${ELAPSED_MINS}m (threshold=${THRESHOLD_MINS}m)" >> "$LOG_FILE"
    fi

    if [ "$ELAPSED_MINS" -ge "$THRESHOLD_MINS" ]; then
        # Load ntfy config
        [ -f "$CONF_FILE" ] && source "$CONF_FILE"

        # Get project name from cwd
        CWD=$(echo "$INPUT" | jq -r '.cwd // empty')
        PROJECT=$(basename "$CWD")

        # --- Extract assistant text ---
        # Priority: last_assistant_message (from hook input) > transcript parsing
        # last_assistant_message is provided by Claude Code directly (no race condition).
        LAST_ASSISTANT_TEXT=$(echo "$INPUT" | jq -r '.last_assistant_message // empty')
        TOOL_NAMES=""

        if [ -n "$LAST_ASSISTANT_TEXT" ]; then
            echo "  -> last_assistant_message (${#LAST_ASSISTANT_TEXT} chars): ${LAST_ASSISTANT_TEXT:0:80}..." >> "$LOG_FILE"
        else
            echo "  -> last_assistant_message empty, falling back to transcript" >> "$LOG_FILE"
            # Fall back to transcript parsing — search recent messages for text
            if [ -n "$TRANSCRIPT" ] && [ -f "$TRANSCRIPT" ]; then
                TRANSCRIPT_LINES=$(wc -l < "$TRANSCRIPT")
                LAST_TYPE=$(tail -1 "$TRANSCRIPT" | jq -r '.type // empty' 2>/dev/null)
                echo "  -> transcript: $TRANSCRIPT ($TRANSCRIPT_LINES lines, last_type=$LAST_TYPE)" >> "$LOG_FILE"

                # Search up to 10 recent assistant messages for text content
                LAST_ASSISTANT_TEXT=$(tac "$TRANSCRIPT" \
                    | grep -m10 '"role":"assistant"' \
                    | jq -r '
                        [.message.content[] | select(.type=="text") | .text]
                        | select(length > 0)
                        | map(gsub("\n"; " ")) | join(" | ")' 2>/dev/null \
                    | sed '/^[[:space:]]*$/d' \
                    | head -1 \
                    | head -c 8000)

                if [ -n "$LAST_ASSISTANT_TEXT" ]; then
                    echo "  -> transcript text (${#LAST_ASSISTANT_TEXT} chars): ${LAST_ASSISTANT_TEXT:0:80}..." >> "$LOG_FILE"
                else
                    # Collect tool names as minimal context
                    TOOL_NAMES=$(tac "$TRANSCRIPT" \
                        | grep -m10 '"role":"assistant"' \
                        | jq -r '[.message.content[] | select(.type=="tool_use") | .name] | .[]' 2>/dev/null \
                        | sort -u | paste -sd', ')
                    echo "  -> no text in last 10 assistant msgs, tool names: ${TOOL_NAMES:-none}" >> "$LOG_FILE"
                fi
            elif [ -n "$TRANSCRIPT" ]; then
                echo "  -> transcript path set but file missing: $TRANSCRIPT" >> "$LOG_FILE"
            else
                echo "  -> no transcript_path in hook input" >> "$LOG_FILE"
            fi
        fi

        TITLE="CC Done (${ELAPSED_MINS}m) — ${PROJECT}"
        jq -n --arg t "$TURN_ID" '{"notified_turn": $t}' > "$TIMESTAMP_FILE"

        # Background the entire summarize+send flow so the hook exits instantly.
        # Haiku summary with fallback to raw text — only one notification sent.
        HAIKU_INPUT=""
        if [ -n "$LAST_ASSISTANT_TEXT" ]; then
            HAIKU_INPUT="${LAST_ASSISTANT_TEXT:0:4000}"
        elif [ -n "$TOOL_NAMES" ]; then
            HAIKU_INPUT="[No text output — assistant used these tools: $TOOL_NAMES]"
        fi

        (
            # Both providers speak the Anthropic Messages format.
            API_VIA="" API_URL="" API_AUTH="" API_MODEL=""
            if [ -n "$OPENROUTER_API_KEY" ]; then
                API_VIA="openrouter"
                API_URL="https://openrouter.ai/api/v1/messages"
                API_AUTH="Authorization: Bearer $OPENROUTER_API_KEY"
                API_MODEL="$OPENROUTER_MODEL"
            elif [ -n "$ANTHROPIC_API_KEY" ]; then
                API_VIA="anthropic"
                API_URL="https://api.anthropic.com/v1/messages"
                API_AUTH="x-api-key: $ANTHROPIC_API_KEY"
                API_MODEL="$ANTHROPIC_MODEL"
            fi
            echo "  -> [bg] subshell started pid=$$ haiku_input_len=${#HAIKU_INPUT} api=${API_VIA:-none}" >> "$LOG_FILE"
            SUMMARY=""
            HTTP_FILE=$(mktemp "${TMPDIR:-/tmp}/ntfy-http.XXXXXX")
            REFUSED_FILE="$HTTP_FILE.refused"  # exists once any summarizer call was refused

            # cut_to_max TEXT -> TEXT cut at the last word that fits, plus "..."
            cut_to_max() {
                local t="${1:0:$SUMMARY_MAX_CHARS}"
                case "$t" in *" "*) t="${t% *}" ;; esac
                printf '%s...' "$t"
            }

            # call_model SYSTEM CONTENT -> prints the reply text; logs one line.
            # Thinking is off: Haiku 5.5 otherwise spends the whole token budget on it.
            call_model() {
                local body raw http out
                body=$(jq -n --arg sys "$1" --arg content "$2" --arg model "$API_MODEL" \
                    '{model: $model, max_tokens: 150, thinking: {type: "disabled"}, system: $sys,
                      messages: [{role: "user", content: $content}]}')
                raw=$(curl -s --max-time 15 -w "\n%{http_code}" \
                    -H "$API_AUTH" \
                    -H "anthropic-version: 2023-06-01" \
                    -H "content-type: application/json" \
                    -d "$body" \
                    "$API_URL" 2>&1)
                http=$(echo "$raw" | tail -1)
                raw=$(echo "$raw" | sed '$d')
                out=$(echo "$raw" | jq -r '[.content[]? | select(.type=="text") | .text] | join("")' 2>/dev/null)
                stop=$(echo "$raw" | jq -r '.stop_reason // empty' 2>/dev/null)
                echo "  -> [bg] haiku: via=$API_VIA http=$http stop=$stop summary_len=${#out} summary='${out:0:100}' raw='${raw:0:200}'" >> "$LOG_FILE"
                printf '%s' "$http" > "$HTTP_FILE"
                # A safety-filter refusal can cut the reply mid-word ("O", 2026-11-30): its
                # text is a fragment, never a summary. Drop it; the raw-text fallback covers it.
                if [ "$stop" = "refusal" ]; then
                    printf 'refusal' > "$REFUSED_FILE"
                    return
                fi
                printf '%s' "$out"
            }

            if [ -n "$HAIKU_INPUT" ] && [ -n "$API_VIA" ]; then
                PROMPT_SECTION=""
                # Context only: a pasted 48k-char prompt must not swamp the reply being summarized.
                [ -n "$USER_PROMPT" ] && PROMPT_SECTION="What the user had asked (context only, do not summarize this): ${USER_PROMPT:0:1000}

"
                SUMMARY=$(call_model \
                    "Write a one-line phone notification (like a text-message preview) for what a coding assistant just reported to its user. Hard limit: $SUMMARY_TARGET_WORDS words. Give only the single most important outcome as a natural sentence; if the user must do something, say what. No labels such as 'Read as:' or 'Needs you: none'. Leave out numbers, names and next steps unless they are the outcome. Never ask questions. Never say you lack context. Plain text, no preamble.
Examples:
Backup job fixed and verified; nothing needed from you.
Tests still failing after the third fix; still working on it.
Blocked: needs you to approve the AWS login." \
                    "${PROMPT_SECTION}Coding assistant reply:
$HAIKU_INPUT")
                # The model overshoots its limit about half the time: ask it to shorten
                # (twice at most), then cut whatever is still too long.
                for _ in 1 2; do
                    [ ${#SUMMARY} -le "$SUMMARY_MAX_CHARS" ] && break
                    SHORTER=$(call_model \
                        "Shorten this phone notification to at most $SUMMARY_TARGET_CHARS characters (it is ${#SUMMARY} now). Keep the main outcome and whether the user must act; drop detail. Output ONLY the shortened text." \
                        "$SUMMARY")
                    [ -n "$SHORTER" ] && [ ${#SHORTER} -lt ${#SUMMARY} ] && SUMMARY="$SHORTER"
                done
                [ ${#SUMMARY} -gt "$SUMMARY_MAX_CHARS" ] && SUMMARY=$(cut_to_max "$SUMMARY")
                # A summarizer that returns nothing must not fail quietly: mark the ping
                # and hand it to oncall (Mac only; oncall drops repeats for 6 h).
                # A refusal is the model's safety filter, not a broken summarizer: mark the
                # ping, don't page oncall.
                if [ -z "$SUMMARY" ] && [ -f "$REFUSED_FILE" ]; then
                    TITLE="$TITLE [no summary: refused]"
                    echo "  -> [bg] SUMMARIZER REFUSED via=$API_VIA" >> "$LOG_FILE"
                elif [ -z "$SUMMARY" ]; then
                    HTTP_STATUS=$(cat "$HTTP_FILE" 2>/dev/null)
                    TITLE="$TITLE [no summary: $API_VIA http ${HTTP_STATUS:-none}]"
                    echo "  -> [bg] SUMMARIZER FAILED via=$API_VIA http=${HTTP_STATUS:-none}" >> "$LOG_FILE"
                    if command -v oncall >/dev/null 2>&1; then
                        oncall report long-job-notify "ntfy summarizer returned no text" \
                            --detail "via=$API_VIA http=${HTTP_STATUS:-none}" \
                            --log "$LOG_FILE" --code "$HOME/.claude/hooks/long-job-notify.sh" >> "$LOG_FILE" 2>&1
                    fi
                fi
            else
                echo "  -> [bg] skipping haiku: haiku_input=${HAIKU_INPUT:+(set)} api=${API_VIA:-none}" >> "$LOG_FILE"
            fi

            # Fallback if Haiku failed or wasn't attempted
            if [ -z "$SUMMARY" ]; then
                if [ -n "$LAST_ASSISTANT_TEXT" ]; then
                    SUMMARY="$LAST_ASSISTANT_TEXT"
                    [ ${#SUMMARY} -gt "$SUMMARY_MAX_CHARS" ] && SUMMARY=$(cut_to_max "$SUMMARY")
                elif [ -n "$TOOL_NAMES" ]; then
                    SUMMARY="Used tools: $TOOL_NAMES"
                elif [ -n "$STOP_REASON" ]; then
                    SUMMARY="$STOP_REASON"
                else
                    SUMMARY="(no summary available)"
                fi
                echo "  -> [bg] using fallback: '${SUMMARY:0:100}'" >> "$LOG_FILE"
            fi

            echo "  -> [bg] SENDING: title='$TITLE' body='${SUMMARY:0:100}...' (start=$START_TIME)" >> "$LOG_FILE"
            NTFY_RESP=$(curl -s -w "\n%{http_code}" -u "$NTFY_USERNAME:$NTFY_PASSWORD" \
                -d "$SUMMARY" \
                -H "Title: $TITLE" \
                -H "Priority: urgent" \
                "https://$NTFY_URL/$NTFY_TOPIC_CC" 2>&1)
            NTFY_EXIT=$?
            NTFY_HTTP=$(echo "$NTFY_RESP" | tail -1)
            NTFY_BODY=$(echo "$NTFY_RESP" | sed '$d' | head -c 200)
            echo "  -> [bg] ntfy: exit=$NTFY_EXIT http=$NTFY_HTTP body='$NTFY_BODY'" >> "$LOG_FILE"
            rm -f "$HTTP_FILE" "$REFUSED_FILE"
            echo "  -> [bg] done $(date '+%Y-%m-%d %H:%M:%S')" >> "$LOG_FILE"
        ) &
        disown
    else
        echo "  -> below threshold, no notification" >> "$LOG_FILE"
    fi
    exit 0
fi

exit 0
