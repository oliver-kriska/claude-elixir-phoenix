#!/usr/bin/env bash
# PostToolUseFailure hook: Provide Elixir-specific debugging hints when Bash commands fail.
# Only triggers for mix compile/test failures. Uses additionalContext to guide Claude.

# Issue #171. This block matches error-critic.sh; a test fails if they drift.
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
COMMAND=$(echo "$INPUT" | jq -r '.tool_input.command // empty')

# A command that only mentions mix (another line, a quote, a heredoc) gets no hint.
PARSED=$(mix_invocation "$COMMAND")
[[ -n "$PARSED" ]] || exit 0

HINTS=""

if printf '%s\n' "$PARSED" | grep -qE 'mix compile'; then
  printf -v HINTS '%s\n' \
    "Compile failure hints:" \
    "- Read the FIRST error — later errors are often cascading" \
    "- Check for missing module aliases or imports" \
    "- If struct error: ensure the struct’s module compiles first" \
    "- If protocol not implemented: check if you need @derive" \
    "- Scope fix to files YOU changed — pre-existing warnings are not your problem"
elif printf '%s\n' "$PARSED" | grep -qE 'mix test'; then
  printf -v HINTS '%s\n' \
    "Test failure hints:" \
    "- Read the assertion error carefully — expected vs got" \
    "- Check test setup (setup/setup_all blocks) for stale data" \
    "- For async test failures: check for shared database state" \
    "- For LiveView test failures: ensure render returns before assertions" \
    "- Run the single failing test first: mix test path/to/test.exs:LINE"
elif printf '%s\n' "$PARSED" | grep -qE 'mix credo'; then
  printf -v HINTS '%s\n' \
    "Credo failure hints:" \
    "- Fix highest priority issues first (consistency, then readability, then refactoring)" \
    "- For module attribute warnings: move to module top" \
    "- For pipe chain warnings: ensure first arg flows through pipe" \
    "- Run with --strict for all issues or without for priority only"
elif printf '%s\n' "$PARSED" | grep -qE 'mix ecto'; then
  printf -v HINTS '%s\n' \
    "Ecto/migration failure hints:" \
    "- For migration failures: check if table/column already exists" \
    "- For rollback issues: ensure down/0 reverses up/0 exactly" \
    "- For constraint errors: check existing data violates new constraint" \
    "- To start fresh in dev, ask the user to run mix ecto.reset (the plugin blocks it for Claude because it destroys all data)"
fi

if [ -n "$HINTS" ]; then
  printf '%s' "$HINTS" | jq -Rs '{hookSpecificOutput: {hookEventName: "PostToolUseFailure", additionalContext: .}}'
fi
