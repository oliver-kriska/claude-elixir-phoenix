#!/usr/bin/env bash
# PostToolUseFailure hook: Structured error consolidation (Critic pattern).
# Inspired by AutoHarness (Lou et al., 2026) Critic→Refiner architecture:
# When repeated failures occur, consolidate error history into structured
# analysis instead of raw retry. Prevents debugging loops.
#
# Complements elixir-failure-hints.sh (generic hints) with failure-specific
# consolidation that detects REPEATED errors and escalates to structured analysis.
#
# Also registered on PostToolUse (Bash, mix): a success resets that command’s
# count, so "attempt #N" means consecutive failures, not lifetime failures.

# Issue #171. This block matches elixir-failure-hints.sh; a test fails if they drift.
# BEGIN mix_invocation
# First line only. Unquoted << ends it. First && or ; segment that is not cd.
# Strips leading VAR=value, env, and time. Prints mix TASK, or MIX_ENV=v mix TASK.
_mix_shift() {
  if (( ${#_mix_w[@]} <= 1 )); then _mix_w=(); else _mix_w=("${_mix_w[@]:1}"); fi
}
_mix_consider() {
  local item task=
  _mix_env=
  (( ${#_mix_words[@]} )) || return 1
  _mix_w=("${_mix_words[@]}")
  while (( ${#_mix_w[@]} )); do
    item=${_mix_w[0]}
    if [[ $item =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; then
      [[ $item == MIX_ENV=* ]] && _mix_env=${item#MIX_ENV=}
      _mix_shift
      continue
    fi
    case $item in
      env | time) _mix_shift; [[ ${_mix_w[0]:-} == -* ]] && _mix_shift ;;
      *) break ;;
    esac
  done
  if [[ ${_mix_w[0]:-} != mix ]]; then
    [[ ${_mix_words[0]:-} == cd ]] && return 2
    return 1
  fi
  task=${_mix_w[1]:-}
  [[ -z $task || $task == -* ]] && task=
  _mix_result=mix${task:+ $task}
  [[ -n ${_mix_env} ]] && _mix_result="MIX_ENV=${_mix_env} ${_mix_result}"
  return 0
}
mix_invocation() {
  local s i=0 n c q word rc sep
  q=
  word=
  s=${1%%$'\n'*}
  n=${#s}
  _mix_words=()
  while (( i <= n )); do
    if (( i == n )); then c=$'\n'; else c=${s:i:1}; fi
    if [[ -n $q ]]; then
      if [[ $c == "$q" ]]; then q=; else word+="$c"; fi
      i=$((i + 1))
      continue
    fi
    if [[ $c == "'" || $c == '"' ]]; then q=$c; i=$((i + 1)); continue; fi
    sep=0
    if [[ $c == '<' && ${s:i:2} == '<<' ]]; then c=$'\n'; fi
    if [[ $c == '&' && ${s:i:2} == '&&' ]]; then sep=1; fi
    if [[ $c == ' ' || $c == $'\t' || $c == ';' || $c == $'\n' || $sep -eq 1 ]]; then
      [[ -n $word ]] && _mix_words+=("$word")
      word=
      if [[ $c == ';' || $c == $'\n' || $sep -eq 1 ]]; then
        _mix_consider
        rc=$?
        if (( rc == 0 )); then printf '%s' "$_mix_result"; return 0; fi
        (( rc == 2 )) || return 0
        _mix_words=()
        [[ $sep -eq 1 ]] && i=$((i + 1))
      fi
      i=$((i + 1))
      [[ $c == $'\n' ]] && return 0
      continue
    fi
    word+="$c"
    i=$((i + 1))
  done
}
# END mix_invocation

INPUT=$(cat)
EVENT=$(echo "$INPUT" | jq -r '.hook_event_name // empty')
COMMAND=$(echo "$INPUT" | jq -r '.tool_input.command // empty')
ERROR=$(echo "$INPUT" | jq -r '.error // empty')
SESSION=$(echo "$INPUT" | jq -j '.session_id // "nosession"' | tr -c '[:alnum:]-' '_')

# A command that only mentions mix (another line, a quote, a heredoc) does not count.
MIX_CMD=$(mix_invocation "$COMMAND")
[[ -n "$MIX_CMD" ]] || exit 0

# Per-session state: a count shared across sessions would escalate a fresh
# session’s first failure straight to the loop analysis.
FAILURE_BASE="${TMPDIR:-/tmp}/.claude-elixir-failures"
FAILURE_DIR="$FAILURE_BASE/$SESSION"

# Key on the parsed invocation. The trailing newline keeps the old echo | tr shape.
CMD_KEY=$(printf '%s\n' "$MIX_CMD" | tr -c '[:alnum:]' '_')

FAILURE_LOG="$FAILURE_DIR/${CMD_KEY}.log"
COUNT_FILE="$FAILURE_DIR/${CMD_KEY}.count"

if [[ "$EVENT" == "PostToolUse" ]]; then
  rm -f "$COUNT_FILE" "$FAILURE_LOG"
  exit 0
fi

mkdir -p "$FAILURE_DIR"
find "$FAILURE_BASE" -type f -mtime +1 -delete 2>/dev/null

# Increment failure count
if [[ -f "$COUNT_FILE" ]]; then
  COUNT=$(cat "$COUNT_FILE")
  COUNT=$((COUNT + 1))
else
  COUNT=1
fi
echo "$COUNT" > "$COUNT_FILE"

# Log this error (keep last 5 for consolidation)
{
  echo "--- Failure #${COUNT} at $(date +%H:%M:%S) ---"
  echo "Command: $COMMAND"
  echo "$ERROR" | head -20
  echo ""
} >> "$FAILURE_LOG"
# Trim to last 5 failures
tail -100 "$FAILURE_LOG" > "$FAILURE_LOG.tmp" && mv "$FAILURE_LOG.tmp" "$FAILURE_LOG"

# First failure: let elixir-failure-hints.sh handle it (generic hints)
if [[ "$COUNT" -lt 2 ]]; then
  exit 0
fi

# 2nd failure: warn about pattern
if [[ "$COUNT" -eq 2 ]]; then
  printf -v HINT '%s\n' \
    "REPEATED FAILURE (attempt #${COUNT}): Same command failed before." \
    "Before retrying, compare this error with the previous one:" \
    "- Identical: the last fix didn’t address the root cause. Re-read the error." \
    "- Different: progress is being made, but a new issue appeared." \
    "- Consider: /phx:investigate for structured root-cause analysis."

  printf '%s' "$HINT" | jq -Rs '{hookSpecificOutput: {hookEventName: "PostToolUseFailure", additionalContext: .}}'
  exit 0
fi

# 3rd+ failure: escalate with consolidated error history (Critic pattern)
# Extract unique error signatures from the log
ERROR_SUMMARY=$(grep -A2 'Failure #' "$FAILURE_LOG" 2>/dev/null | grep -v '^--$' | tail -30)

printf -v CRITIC_ANALYSIS '%s\n' \
  "DEBUGGING LOOP DETECTED (attempt #${COUNT}): ${MIX_CMD} has failed ${COUNT} times." \
  "" \
  "CRITIC ANALYSIS — Consolidated error history:" \
  "${ERROR_SUMMARY}" \
  "" \
  "STRUCTURED RECOVERY — this fix has failed ${COUNT} times, so change the approach rather than retrying it:" \
  "1. Read the full error output from attempt #1 (the root cause is usually there)" \
  "2. Check whether the errors are identical (same root cause) or different (cascading)" \
  "3. If identical: your mental model of the code is wrong. Re-read the source file" \
  "4. If cascading: fix the first error only; downstream errors often resolve with it" \
  "5. Consider: /phx:investigate for structured root-cause analysis" \
  "6. Consider: grep .claude/solutions/ for previously solved similar errors"

printf '%s' "$CRITIC_ANALYSIS" | jq -Rs '{hookSpecificOutput: {hookEventName: "PostToolUseFailure", additionalContext: .}}'
