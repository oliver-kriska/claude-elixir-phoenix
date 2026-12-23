#!/usr/bin/env bash
# PreToolUse hook: block dangerous Bash operations before execution.
# Emits permissionDecision: "deny" via JSON output and includes
# `additionalContext` so the safer alternative survives into Claude’s next
# turn (CC 2.1.110+ preserves additionalContext on blocked tool calls).
#
# Elixir-specific branches self-gate on mix.exs presence (see PR #55,
# "gate hooks on mix.exs to fix cross-project bleed"). The git force-push
# block is intentionally global and stays ungated.
#
# FAIL-OPEN CONTRACT: every intentional deny goes through emit_block (JSON
# permissionDecision + exit 0). Never add a deny path that relies on a
# non-zero exit code. A syntax error makes bash exit 2, the blocking exit
# code (a copy with merge-conflict markers once blocked every Bash call), so
# test_hook_scripts_parse keeps syntax errors and conflict markers out. The
# script must not re-run itself (`bash -n <path>`) or look programs up with
# `command -v`: the plugin directory blocks a script that runs another path.

if ! jq --version >/dev/null 2>&1; then
  printf '%s\n' \
    'elixir-phoenix safety hook disabled: jq is unavailable (failing open).' >&2
  exit 0
fi

INPUT=$(cat)
TOOL=$(echo "$INPUT" | jq -r '.tool_name // empty' 2>/dev/null)
[[ "$TOOL" == "Bash" ]] || exit 0

COMMAND=$(echo "$INPUT" | jq -r '.tool_input.command // empty' 2>/dev/null)
[[ -n "$COMMAND" ]] || exit 0

# The shell drops a backslash-newline and joins the lines, so a step split over
# two lines matches no line-based pattern below. Check the joined text as well
# as the original: a prefix such as GIT_SSH=x before the break hides the step
# only in the joined form.
#
# Reads shell text on stdin. A comment line does not continue. Blank lines after
# a joined line replace the lines it took in, so line numbers in a script stay
# right. A line that itself starts a MIX_ENV=prod step begins a new line: text
# before the break (`sudo \`, a trailing comment) must not hide the step from the
# start-of-line anchor.
ASSIGNS='(env[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+)*'
COMMENT_LINE='^[[:space:]]*#'
PROD_LINE="^[[:space:](]*${ASSIGNS}MIX_ENV=prod"
join_continued_lines() {
  local line joined=0
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ $joined -gt 0 && "$line" == *MIX_ENV=prod* && $line =~ $PROD_LINE ]]; then
      while ((joined > 0)); do
        printf '\n'
        joined=$((joined - 1))
      done
    fi
    if [[ "$line" == *\\ && ($joined -gt 0 || ! $line =~ $COMMENT_LINE) ]]; then
      printf '%s' "${line%\\}"
      joined=$((joined + 1))
    else
      printf '%s\n' "$line"
      while ((joined > 0)); do
        printf '\n'
        joined=$((joined - 1))
      done
    fi
  done
}
JOINED=$COMMAND
if [[ "$COMMAND" == *$'\\\n'* ]]; then
  JOINED=$(join_continued_lines <<< "$COMMAND")
  COMMAND+=$'\n'$JOINED
fi

proj="${CLAUDE_PROJECT_DIR:-$PWD}"
is_elixir=0
[ -f "$proj/mix.exs" ] && is_elixir=1

# emit_block CONTEXT REASON_LINE... joins the reason lines with newlines.
emit_block() {
  local ctx="$1" reason
  shift
  printf -v reason '%s\n' "$@"
  reason=${reason%$'\n'}
  jq -nc --arg reason "$reason" --arg ctx "$ctx" \
    '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: $reason, additionalContext: $ctx}}'
  exit 0
}

# START anchors every pattern: start of a line (after whitespace or subshell
# parens) or a shell separator. See the ANCHOR NOTE below. A quoted mention such
# as `echo "pkill -f beam"` therefore never matches.
START='(^[[:space:](]*|[;&|]+[[:space:]]*)'

# Elixir-only: destructive Ecto operations.
# Anchored on start-of-line or shell command separators (;, &, |, &&, ||) so a
# quoted mention inside `echo "do not run mix ecto.reset"` doesn’t trigger.
# Tolerates an optional `env` and env-var assignment prefix run
# (`MIX_ENV=test mix ecto.reset`), `mix do ecto.drop`, and multiple spaces —
# a plain word like `echo` is not an assignment, so quoted mentions stay safe.
# Trailing class requires `reset`/`drop` to be followed by whitespace, comma
# (`mix do ecto.drop, ecto.create`), separator, `)`, or end-of-command —
# preserving sibling tasks like `mix ecto.gen.migration`.
# See ANCHOR NOTE below the force-push pattern for `^[[:space:](]*`.
#
# One case asks instead of denying: dropping a partitioned test database.
# `mix test` creates one database per MIX_TEST_PARTITION suffix (Phoenix’s
# config/test.exs appends the suffix to the database name), and nothing removes
# them, so they pile up. The hook can’t tell whose partition a suffix is, so it
# never allows the drop: it returns permissionDecision "ask" and the user
# confirms. It asks only when all of these hold, and denies otherwise:
#   - the whole command is `MIX_ENV=test MIX_TEST_PARTITION=<suffix> mix
#     ecto.drop [--quiet]`, one line, nothing chained (`ecto.reset` never asks);
#   - the session mode is one where "ask" shows a prompt (default, acceptEdits,
#     auto, plan). Under bypassPermissions or dontAsk, or with no mode in the
#     input, an "ask" might run unseen, so the drop is denied;
#   - the host is Claude Code. The Codex build rewrites HOST, and its copy
#     always denies, since Codex hooks are not documented to prompt on "ask";
#   - config/test.exs in the directory the command runs in (hook input cwd)
#     has at least one `database:` line and every uncommented one reads
#     MIX_TEST_PARTITION. A bare ecto.drop drops every repo in :ecto_repos, so
#     one repo without the suffix would lose the shared test database;
#   - test.exs sets no `url:` and runtime.exs has no `config_env() == :test`
#     branch, either of which could point the repo at another database.
HOST="Claude Code"
PARTITION_DROP='^[[:space:]]*MIX_ENV=test[[:space:]]+MIX_TEST_PARTITION=([A-Za-z0-9_-]+)[[:space:]]+mix[[:space:]]+ecto[.]drop([[:space:]]+--quiet)?[[:space:]]*$'
PARTITION_DB='System[.]get_env[(]"MIX_TEST_PARTITION"[)]'
partition_drop() {
  local mode dir line db_lines=0
  [[ $HOST == Claude* ]] || return 1
  [[ "$COMMAND" != *$'\n'* && $COMMAND =~ $PARTITION_DROP ]] || return 1
  PARTITION_SUFFIX=${BASH_REMATCH[1]}
  mode=$(echo "$INPUT" | jq -r '.permission_mode // empty' 2>/dev/null)
  case "$mode" in
    default | acceptEdits | auto | plan) ;;
    *) return 1 ;;
  esac
  dir=$(echo "$INPUT" | jq -r '.cwd // empty' 2>/dev/null)
  [[ -n "$dir" ]] || dir=$proj
  [[ -f "$dir/mix.exs" && -r "$dir/config/test.exs" ]] || return 1
  while IFS= read -r line || [[ -n "$line" ]]; do
    line=${line%%#[^{]*}
    [[ $line =~ (^|[[:space:],])url: ]] && return 1
    [[ $line =~ (^|[[:space:],])database: ]] || continue
    [[ $line =~ $PARTITION_DB ]] || return 1
    db_lines=$((db_lines + 1))
    PARTITION_DB_LINE=${line#"${line%%[![:space:]]*}"}
  done <"$dir/config/test.exs"
  [[ $db_lines -gt 0 ]] || return 1
  if [[ -f "$dir/config/runtime.exs" ]] &&
    grep -v '^[[:space:]]*#' "$dir/config/runtime.exs" 2>/dev/null | grep -qE 'config_env[(][)][[:space:]]*==[[:space:]]*:test'; then
    return 1
  fi
  PARTITION_DIR=$dir
}

# emit_ask REASON: a permission prompt for the user. The reason is shown to
# them; Claude sees it only if a headless run turns the ask into a denial.
emit_ask() {
  jq -nc --arg reason "$1" \
    '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "ask", permissionDecisionReason: $reason}}'
  exit 0
}

ECTO_RESET="${START}${ASSIGNS}mix[[:space:]]+(do[[:space:]]+)?ecto[.](reset|drop)([[:space:];&|,)]|$)"

# block_ecto_reset WHERE: WHERE is empty or names the script and line.
block_ecto_reset() {
  emit_block \
    "The user’s previous Bash call (‘mix ecto.reset’ / ‘mix ecto.drop’$1) was blocked by the elixir-phoenix plugin to prevent data loss. Prefer ‘mix ecto.rollback --step 1’ to undo the last migration, ‘mix ecto.migrate’ to apply pending ones, or author a corrective migration with ‘mix ecto.gen.migration NAME’. To remove a test partition database this session created, run ‘MIX_ENV=test MIX_TEST_PARTITION=<suffix> mix ecto.drop’ alone from the project directory: the user is asked to confirm it, when every database in config/test.exs reads MIX_TEST_PARTITION and the session is not in bypassPermissions or dontAsk mode. Do not retry the reset/drop unless the user explicitly asks again." \
    "BLOCKED: Destructive database operation detected$1." \
    "mix ecto.reset/drop will destroy all data. If intentional, run manually" \
    "outside Claude Code. Safer alternatives:" \
    "- mix ecto.rollback --step 1 (undo last migration)" \
    "- mix ecto.migrate (apply pending migrations)" \
    "- MIX_ENV=test MIX_TEST_PARTITION=<suffix> mix ecto.drop, run alone," \
    "  asks the user to confirm dropping one test partition"
}

if [[ "$is_elixir" == 1 ]] && printf '%s\n' "$COMMAND" | grep -qE "$ECTO_RESET"; then
  if partition_drop; then
    emit_ask "elixir-phoenix: drop the test database for MIX_TEST_PARTITION=$PARTITION_SUFFIX in $PARTITION_DIR? config/test.exs names it with $PARTITION_DB_LINE. Any other worktree or session using the same suffix shares this database and loses it too. Allow only if this partition is yours."
  fi
  block_ecto_reset ""
fi

# Global: force-push (intentionally not gated on mix.exs).
#
# Issue #61: the previous pattern `git push.*(--force|-f)\b` matched
# `--force-with-lease` — in ERE, `\b` is a boundary between word (`e`) and
# non-word (`-`), so `--force-` triggered the boundary and the whole flag
# matched. It also scanned past `&&`/`;`/`|` and tripped on quoted strings
# elsewhere on the line. This anchored pattern fixes both:
#
#   - `(^[[:space:](]*|[;&|]+[[:space:]]*)` — start-of-line or after a shell
#     command separator. Plain whitespace is NOT an anchor mid-line, so
#     `echo "git push --force"` no longer matches (`git push` is preceded by a
#     space inside the quote, not a separator).
#   - `[^;|&]*[[:space:]]` — scan stays within the current command, so a later
#     `&& gh ... --force-with-lease` on the same line is out of scope.
#   - `(--force|-f)([[:space:];&|)]|$)` — the flag must end at a word terminator
#     (whitespace, separator, `)`, or end-of-command). `--force-with-lease` ends
#     in `-`, which is not a terminator, so it is allowed; `--force` and `-f` as
#     real flags are still blocked.
#
# ANCHOR NOTE (CC 2.1.223 class of bug, fixed here 2026-08-10). The
# start-of-line alternative was a bare `^`, which permitted NO leading
# whitespace — so `\tmix ecto.drop`, `  git push --force`, and
# `(MIX_ENV=prod mix release)` all executed while evading every deny. Claude
# Code fixed the same padding-hides-the-command hole in its own permission
# prompts in 2.1.223. `^[[:space:](]*` now absorbs leading whitespace and
# subshell parens.
#
# `(` is deliberately NOT added to the separator class `[;&|]`. Doing so would
# make `echo "(git push --force)"` match, reintroducing the quoted-mention
# false positive that issue #61 fixed. Only the start-of-line branch is widened.
#
# Invisible Unicode padding (U+00A0 et al) is intentionally out of scope: the
# shell would treat ` mix` as a command named ` mix`, which does not
# execute, so it is not an evasion path.
FORCE_PUSH="${START}git push[^;|&]*[[:space:]](--force|-f)([[:space:];&|)]|$)"

# block_force_push WHERE
block_force_push() {
  emit_block \
    "The user’s previous ‘git push --force’ / ‘git push -f’$1 was blocked by the elixir-phoenix plugin. Use ‘git push --force-with-lease’ which refuses to clobber unseen commits. Only the user should run an unguarded force-push (via ‘!’ prefix in their terminal). Do not retry." \
    "BLOCKED: Force push detected$1 — this rewrites remote history." \
    "If intentional, run manually outside Claude Code." \
    "Safer alternative: git push --force-with-lease"
}

if printf '%s\n' "$COMMAND" | grep -qE "$FORCE_PUSH"; then
  block_force_push ""
fi

# The pattern kill and MIX_ENV=prod checks are Elixir-only. All four checks also
# read any local script the command runs, so a denied step cannot hide in
# `scripts/x.sh`.

RUNNER='(sudo[[:space:]]+)?([^[:space:];&|()]*/)?'

# Pattern kills of BEAM processes. pkill/killall (and kill fed by pgrep) match
# every process on the machine, so `pkill -f beam` also stops the user’s own
# servers, IEx shells and ElixirLS. A name matches as a whole word, case-
# insensitively: `perl` does not match `erl`, `beam.smp` and `Elixir.App` do.
# Plain `kill PID`, `kill -0 PID` and `kill %1` never match.
KILL_ARGS='[[:space:]]([^;&|]*[^[:alnum:]_;&|])?'
BEAM_NAMES='(beam|beam[.]smp|erl|erlang|epmd|elixir|iex|mix|phx[.]server)([^[:alnum:]_]|$)'
WORD_END='([[:space:]]|$)'
KILL_PATTERN="${START}${RUNNER}(pkill|killall)${KILL_ARGS}${BEAM_NAMES}"
KILL_PGREP="${START}${RUNNER}kill[[:space:]][^;&|]*[$][(][[:space:]]*pgrep${KILL_ARGS}${BEAM_NAMES}"
PGREP_XARGS="${START}pgrep${KILL_ARGS}${BEAM_NAMES}([^;&|]*[|])?[[:space:]]*xargs[[:space:]]([^;&|]*[[:space:]])?kill${WORD_END}"

# MIX_ENV=prod is for building a release. PROD_STEP captures each command
# that sets it, up to the next separator; prod_step_allowed decides.
PROD_STEP="${START}${ASSIGNS}MIX_ENV=prod([[:space:]]+[A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*)*[[:space:]]+[^;&|)]*"
LEAD_ASSIGN='^[[:space:]]+[A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*'
MIX_WORD='^[[:space:]]+mix([[:space:]]|$)'
IEX_WORD='^[[:space:]]+iex([[:space:]]|$)'
DO_WORD='^[[:space:]]*do([[:space:]]|$)'
FIRST_WORD='^[[:space:]]*([^[:space:]]+)'
ONLY_PROD='[[:space:]]--only[[:space:]=]+prod([[:space:]]|$)'
STEP_TEXT='MIX_ENV=prod.*[^[:space:]]'

# Local scripts the command runs: `bash|sh|zsh|source|. FILE`, `./FILE`,
# `../FILE` and `DIR/FILE.sh`. The file path is the last word of each match.
SCRIPT_RUN="${START}${ASSIGNS}(([^[:space:];&|()<>]*/)?(bash|sh|zsh|source|[.])([[:space:]]+-[-A-Za-z]+)*[[:space:]]+[^[:space:];&|()<>-][^[:space:];&|()<>]*|[.][.]?/[^[:space:];&|()<>]+|[^[:space:];&|()<>=]*/[^[:space:];&|()<>/]*[.]sh)"

# prod_task_allowed TASK_AND_ARGS: succeeds for a build-only mix task.
prod_task_allowed() {
  [[ $1 =~ $FIRST_WORD ]] || return 1
  case "${BASH_REMATCH[1]}" in
    release | compile | deps.compile | assets.deploy | phx.digest) return 0 ;;
    deps.get) [[ $1 =~ $ONLY_PROD ]] ;;
    *) return 1 ;;
  esac
}

# prod_step_allowed SEGMENT: succeeds unless SEGMENT runs iex, or a mix task
# outside the build allowlist, under MIX_ENV=prod. `mix do` passes only when
# every task in it does. Other programs (`MIX_ENV=prod make`) pass.
prod_step_allowed() {
  local rest=${1#*MIX_ENV=prod} list
  while [[ $rest =~ $LEAD_ASSIGN ]]; do
    rest=${rest:${#BASH_REMATCH[0]}}
  done
  [[ $rest =~ $IEX_WORD ]] && return 1
  [[ $rest =~ $MIX_WORD ]] || return 0
  rest=${rest:${#BASH_REMATCH[0]}}
  if [[ $rest =~ $DO_WORD ]]; then
    list=${rest:${#BASH_REMATCH[0]}}
    list=${list//+/,}
    while :; do
      prod_task_allowed "${list%%,*}" || return 1
      [[ $list == *,* ]] || return 0
      list=${list#*,}
    done
  fi
  prod_task_allowed "$rest"
}

# prod_violation [defer]: reads shell text on stdin and prints LINE:SEGMENT for
# the first MIX_ENV=prod step that is not allowed. With `defer`, a step ending in
# a backslash is left to the joined text: `MIX_ENV=prod mix \` may go on with
# `release`. Pass it only when the joined text is checked too.
prod_violation() {
  local hit
  grep -nIoE "$PROD_STEP" | while IFS= read -r hit; do
    [[ "${1:-}" == defer && "$hit" == *\\ ]] && continue
    if ! prod_step_allowed "${hit#*:}"; then
      printf '%s\n' "$hit"
      break
    fi
  done
}

# block_beam_kill WHERE: WHERE is empty or names the script and line.
block_beam_kill() {
  emit_block \
    "The previous Bash call was blocked by the elixir-phoenix plugin: it runs a pattern kill naming a BEAM process$1 (‘pkill -f beam’, ‘pkill -f phx.server’, ‘killall beam.smp’, or ‘kill’ fed by ‘pgrep’). A pattern kill stops every matching process on the machine, including the user’s own Phoenix servers, IEx shells and ElixirLS. Stop only the process you started, by PID: start it in the background, record its PID with ‘pid=\$!’ right after, and stop it with ‘kill \$pid’. If you started it as a background task, stop that task instead. When the kill sits in a script, change the script the same way. Do not retry the pattern kill." \
    "BLOCKED: pattern kill of BEAM processes$1." \
    "pkill/killall, or kill fed by pgrep, naming beam, erl, epmd, elixir," \
    "iex, mix or phx.server stops every matching process on the machine," \
    "including the user’s other servers, IEx shells and ElixirLS." \
    "Stop only the process you started, by PID:" \
    "- start it in the background and record pid=\$! right after" \
    "- stop it with kill \$pid (kill -0 \$pid checks it is still running)"
}

# block_prod_step STEP WHERE
block_prod_step() {
  emit_block \
    "The previous Bash call was blocked by the elixir-phoenix plugin: it runs ‘$1’$2. Under MIX_ENV=prod only build steps are allowed: ‘mix release’, ‘mix compile’, ‘mix deps.compile’, ‘mix assets.deploy’, ‘mix phx.digest’ and ‘mix deps.get --only prod’. Every other mix task, and ‘iex -S mix’, runs the app or its code with production config and is denied. Run it under MIX_ENV=dev or MIX_ENV=test, or ask the user to run it outside Claude Code. Do not retry it under MIX_ENV=prod, and do not move it into a script: the scripts a command runs are checked too." \
    "BLOCKED: $1$2." \
    "MIX_ENV=prod is allowed only for build steps:" \
    "- mix release, mix compile, mix deps.compile" \
    "- mix assets.deploy, mix phx.digest, mix deps.get --only prod" \
    "Every other mix task under MIX_ENV=prod, and iex, is denied: it runs" \
    "the app or its code with production config (mix ecto.migrate," \
    "mix run, mix phx.server, iex -S mix). If intentional, run it" \
    "manually outside Claude Code."
}

# step_text SEGMENT: the step from MIX_ENV=prod on, for the deny message.
step_text() {
  if [[ $1 =~ $STEP_TEXT ]]; then
    printf '%s' "${BASH_REMATCH[0]}"
  else
    printf '%s' "$1"
  fi
}

if [[ "$is_elixir" == 1 && ($COMMAND == *kill* || $COMMAND == *pgrep*) ]] &&
  printf '%s\n' "$COMMAND" | grep -qiE -e "$KILL_PATTERN" -e "$KILL_PGREP" -e "$PGREP_XARGS"; then
  block_beam_kill ""
fi

if [[ "$is_elixir" == 1 && $COMMAND == *MIX_ENV=prod* ]]; then
  hit=$(printf '%s\n' "$JOINED" | prod_violation)
  [[ -n "$hit" ]] && block_prod_step "$(step_text "${hit#*:}")" ""
fi

# script_text: the script being checked, as written or with its lines joined.
script_text() {
  if [[ $form == joined ]]; then
    printf '%s\n' "$text"
  else
    cat "$file"
  fi
}

# scan_script PATH [defer]: denies when the script holds a denied step.
scan_script() {
  local hit
  hit=$(script_text | grep -m 1 -nIE "$FORCE_PUSH")
  [[ -n "$hit" ]] && block_force_push " in $1, line ${hit%%:*}"
  [[ "$is_elixir" == 1 ]] || return 0
  hit=$(script_text | grep -m 1 -nIE "$ECTO_RESET")
  [[ -n "$hit" ]] && block_ecto_reset " in $1, line ${hit%%:*}"
  hit=$(script_text | grep -m 1 -nIiE -e "$KILL_PATTERN" -e "$KILL_PGREP" -e "$PGREP_XARGS")
  [[ -n "$hit" ]] && block_beam_kill " in $1, line ${hit%%:*}"
  hit=$(script_text | prod_violation "${2:-}")
  [[ -n "$hit" ]] && block_prod_step "$(step_text "${hit#*:}")" " in $1, line ${hit%%:*}"
}

# Scripts: a file that does not exist or cannot be read is skipped (fail
# open). Relative paths resolve against the hook input cwd. Every script is
# checked as written before any is checked with its continued lines joined:
# joining is slower, and a hook timeout lets the command run. `grep -I` keeps
# binaries (`./tool`) out of the join.
runs=$(printf '%s\n' "$COMMAND" | grep -oE "$SCRIPT_RUN")
[[ -n "$runs" ]] || exit 0
cwd=$(echo "$INPUT" | jq -r '.cwd // empty' 2>/dev/null)
[[ -n "$cwd" ]] || cwd=$proj

for form in written joined; do
  while IFS= read -r run; do
    path=${run##*[[:space:]]}
    path=${path##*[;&|(]}
    case "$path" in
      /*) file=$path ;;
      *) file="$cwd/$path" ;;
    esac
    [[ -f "$file" && -r "$file" ]] || continue
    defer=''
    grep -qI '\\$' "$file" 2>/dev/null && defer=defer
    if [[ $form == written ]]; then
      scan_script "$path" "$defer" 2>/dev/null
    elif [[ -n "$defer" ]]; then
      text=$(join_continued_lines < "$file")
      scan_script "$path" 2>/dev/null
    fi
  done <<< "$runs"
done

exit 0
