#!/usr/bin/env bash
# PostToolUseFailure hook: Provide Elixir-specific debugging hints when Bash commands fail.
# Only triggers for mix compile/test failures. Uses additionalContext to guide Claude.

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
COMMAND=$(echo "$INPUT" | jq -r '.tool_input.command // empty')

# A command that only mentions mix (another line, a quote, a heredoc) gets no hint.
PARSED=$(mix_invocation "$COMMAND")
[[ -n "$PARSED" ]] || exit 0

TASK=${PARSED##* }
HINTS=""

if [[ $TASK == compile || $TASK == compile.* ]]; then
  printf -v HINTS '%s\n' \
    "Compile failure hints:" \
    "- Read the FIRST error — later errors are often cascading" \
    "- Check for missing module aliases or imports" \
    "- If struct error: ensure the struct’s module compiles first" \
    "- If protocol not implemented: check if you need @derive" \
    "- Scope fix to files YOU changed — pre-existing warnings are not your problem"
elif [[ $TASK == test || $TASK == test.* ]]; then
  printf -v HINTS '%s\n' \
    "Test failure hints:" \
    "- Read the assertion error carefully — expected vs got" \
    "- Check test setup (setup/setup_all blocks) for stale data" \
    "- For async test failures: check for shared database state" \
    "- For LiveView test failures: ensure render returns before assertions" \
    "- Run the single failing test first: mix test path/to/test.exs:LINE"
elif [[ $TASK == credo || $TASK == credo.* ]]; then
  printf -v HINTS '%s\n' \
    "Credo failure hints:" \
    "- Fix highest priority issues first (consistency, then readability, then refactoring)" \
    "- For module attribute warnings: move to module top" \
    "- For pipe chain warnings: ensure first arg flows through pipe" \
    "- Run with --strict for all issues or without for priority only"
elif [[ $TASK == ecto || $TASK == ecto.* ]]; then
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
