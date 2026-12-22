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

# The directory forbids sourcing helpers. The hook suite compares both copies.
# BEGIN mix_invocation
# Only accept setup followed by one invocation. Bash reports the status of
# the whole command, so a pipeline or a command after mix is ambiguous.
mix_invocation() {
  local s=$1 word='' env_key='' task arg delim
  local plain="^[^[:space:]'\"\\\\;&|<]+" single="^'([^']*)'" double='^"([^"\\]|\\.)*"'
  local heredoc="^<<[[:blank:]]*['\"]?([[:alnum:]_]+)['\"]?[[:blank:]]*$"
  local operators=$'[;&|\n]'
  set --
  while [[ -n $s ]]; do
    if [[ $s == '#'* && -z $word ]]; then
      s=${s#"${s%%$'\n'*}"}
      continue
    elif [[ $s =~ $plain ]]; then
      word+=${BASH_REMATCH[0]}
    elif [[ $s =~ $single || $s =~ $double ]]; then
      arg=${BASH_REMATCH[0]}
      word+=${arg:1:${#arg}-2}
    elif [[ $s == \\?* ]]; then
      [[ ${s:1:1} == $'\n' ]] || word+=${s:1:1}
      s=${s:2}
      continue
    else
      if [[ $s == '&'[0-9]* && $word == *'>' ]]; then
        s=${s:2}
        continue
      fi
      if [[ -n $word ]]; then
        # Avoid tokenizing arbitrary scripts and large arguments to unrelated tools.
        if (( $# == 0 )); then
          case $word in
            cd|export|env|time|timeout|mise|direnv|rtk|mix|*=*) ;;
            *) return 1 ;;
          esac
        fi
        # A long list of test files cannot change the key or exit status.
        if (( $# )) && [[ ${!#} == mix && ! $s =~ $operators ]]; then break; fi
        set -- "$@" "$word"
        word=
      fi
      case $s in
        ' '*|$'\t'*) s=${s#"${s%%[![:blank:]]*}"}; continue ;;
        '<<'*)
          [[ ${s%%$'\n'*} =~ $heredoc ]] || return 1
          delim=${BASH_REMATCH[1]}
          [[ $s == *$'\n'"$delim" && $s != *$'\n'"$delim"$'\n'* ]] || return 1
          break ;;
        '&&'*|';'*|$'\n'*)
          case ${1:-} in
            ''|cd) ;;
            export)
              shift
              for arg in "$@"; do
                [[ $arg =~ ^[A-Za-z_][A-Za-z0-9_]*= ]] || return 1
                [[ $arg == MIX_ENV=* ]] && env_key=$arg
              done ;;
            *) return 1 ;;
          esac
          set --
          if [[ $s == '&&'* ]]; then s=${s:2}; else s=${s:1}; fi
          continue ;;
        *) return 1 ;;
      esac
    fi
    s=${s:${#BASH_REMATCH[0]}}
  done
  [[ -n $word ]] && set -- "$@" "$word"
  while (( $# )); do
    case $1 in
      env)
        shift
        while [[ $1 == -* ]]; do
          case $1 in
            -u|--unset) shift 2 || return 1 ;;
            -i|--ignore-environment|--) shift ;;
            *) return 1 ;;
          esac
        done ;;
      time) shift; if [[ $1 == -p ]]; then shift; fi ;;
      timeout) [[ $2 =~ ^[0-9]+[smhd]?$ ]] || return 1; shift 2 ;;
      mise) [[ $2 == exec && $3 == -- ]] || return 1; shift 3 ;;
      direnv) [[ $2 == exec && $3 == . ]] || return 1; shift 3 ;;
      rtk) [[ $2 == mix ]] || return 1; shift ;;
      mix) break ;;
      *)
        [[ $1 =~ ^[A-Za-z_][A-Za-z0-9_]*= ]] || return 1
        [[ $1 == MIX_ENV=* ]] && env_key=$1
        shift ;;
    esac
  done
  [[ $1 == mix ]] || return 1
  task=$2
  [[ $task =~ ^[[:alnum:]_.:-]+$ && $task != -* ]] || task=
  printf '%s' "${env_key:+$env_key }mix${task:+ $task}"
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
