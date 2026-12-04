#!/usr/bin/env bash
# Regression tests for hooks/scripts/block-dangerous-ops.sh
#
# Run: bash plugins/elixir-phoenix/hooks/tests/block-dangerous-ops_test.sh
#
# Issue #61: the previous force-push regex `git push.*(--force|-f)\b` matched
# `--force-with-lease` (because `\b` is a word boundary and the hyphen after
# `--force` is non-word) and also scanned past command separators, so a real
# force-push, the lease variant, and unrelated commands sharing a line all
# triggered the same deny.
#
# Anchor bypass (2026-08-10, CC 2.1.223 class of bug): the start-of-line
# alternative was a bare `^`, permitting no leading whitespace — so a leading
# tab/space, or a subshell wrapper `(cmd)`, executed while evading every deny.
# The anchor is now `^[[:space:](]*`. `(` stays OUT of the separator class so
# `echo "(git push --force)"` still does NOT match (issue #61 protection).
#
# Tests check three categories per pattern:
#   1. Real dangerous command  → MUST block
#   2. Safer alternative       → MUST allow
#   3. Lookalike string nearby → MUST allow (no scan-past-separator)

set -u

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
HOOK="$SCRIPT_DIR/../scripts/block-dangerous-ops.sh"

if [[ ! -x "$HOOK" ]]; then
  echo "FATAL: $HOOK not executable" >&2
  exit 2
fi

PASS=0
FAIL=0
FAILED_CASES=()

# run_hook EXPECTED COMMAND TOOL_NAME
#   EXPECTED  = "block" | "allow" | "ask"
#   HOOK_MODE / HOOK_CWD, when set, become the input's permission_mode / cwd
#   COMMAND   = shell command string passed as tool_input.command
#   TOOL_NAME = "Bash" by default
run_hook() {
  local expected="$1"
  local cmd="$2"
  local tool="${3:-Bash}"

  local payload
  payload=$(jq -nc --arg t "$tool" --arg c "$cmd" \
    --arg m "${HOOK_MODE:-}" --arg w "${HOOK_CWD:-}" \
    '{tool_name: $t, tool_input: {command: $c}}
      + (if $m == "" then {} else {permission_mode: $m} end)
      + (if $w == "" then {} else {cwd: $w} end)')

  local out
  out=$(echo "$payload" | bash "$HOOK" 2>/dev/null)

  local actual="allow"
  if [[ -n "$out" ]] && echo "$out" | jq -e '.hookSpecificOutput.permissionDecision == "deny"' >/dev/null 2>&1; then
    actual="block"
  elif [[ -n "$out" ]] && echo "$out" | jq -e '.hookSpecificOutput.permissionDecision == "ask"' >/dev/null 2>&1; then
    actual="ask"
  fi

  if [[ "$actual" == "$expected" ]]; then
    PASS=$((PASS + 1))
    printf '  \033[32m✓\033[0m %s: %s\n' "$expected" "$cmd"
  else
    FAIL=$((FAIL + 1))
    FAILED_CASES+=("expected=$expected actual=$actual cmd=$cmd")
    printf '  \033[31m✗\033[0m want=%s got=%s :: %s\n' "$expected" "$actual" "$cmd"
  fi
}

echo "── git push --force / --force-with-lease ──────────────────────"

# Real force-push: MUST block
run_hook block "git push --force"
run_hook block "git push -f"
run_hook block "git push --force origin main"
run_hook block "git push -f origin main"
run_hook block "git push origin main --force"
run_hook block "git push origin main -f"
run_hook block "git push --force-with-lease=ref --force"  # lease + raw force together
run_hook block "cd repo && git push --force"
run_hook block "cd repo; git push -f"

# Anchor bypasses: leading whitespace / subshell wrapper. MUST block.
run_hook block "$(printf '\tgit push --force')"
run_hook block "  git push --force"
run_hook block "  git push -f origin main"
run_hook block "(git push --force)"
run_hook block "( git push -f )"
run_hook block "(cd repo && git push --force)"

# Lease variant: MUST allow (issue #61 headline)
run_hook allow "git push --force-with-lease"
run_hook allow "git push --force-with-lease origin main"
run_hook allow "git push --force-with-lease=refs/heads/main origin main"
run_hook allow "git push origin main --force-with-lease"
run_hook allow "git push --force-with-includes"  # hypothetical future flag

# Scan-past-separator false positives: MUST allow
run_hook allow 'git push origin main && gh issue create --body "use --force-with-lease"'
run_hook allow 'git push origin main; echo "next step uses --force-with-lease"'
run_hook allow 'echo "do not run git push --force without --force-with-lease"'

# Quoted mention wrapped in parens: `(` must NOT act as a mid-line separator,
# or the issue #61 protection regresses. MUST allow.
run_hook allow 'echo "(git push --force)"'
run_hook allow 'gh pr comment --body "never (git push --force) on main"'

# Unrelated commands: MUST allow
run_hook allow "git status"
run_hook allow "git push origin main"
run_hook allow "git push --tags"
run_hook allow "git pull --force"  # not a push
run_hook allow "tail -f /var/log/app.log"
run_hook allow "rm -f file.txt"
run_hook allow "find . -name '*.ex' -exec grep -f patterns {} +"

# Different tool: MUST allow (hook gates on Bash)
run_hook allow "git push --force" Edit

echo ""
echo "── mix ecto.reset / drop (Elixir-only, requires mix.exs) ───────"

# Without mix.exs in CWD, the elixir blocks are silent. Create a temp dir.
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
touch "$TMP/mix.exs"
export CLAUDE_PROJECT_DIR="$TMP"

run_hook block "mix ecto.reset"
run_hook block "mix ecto.drop"
run_hook block "mix ecto.reset --quiet"
run_hook block "cd app && mix ecto.reset"

# Env-prefix / mix-do / spacing bypasses (deep-audit 2026-07-03): MUST block
run_hook block "MIX_ENV=test mix ecto.reset"
run_hook block "MIX_ENV=dev mix ecto.reset"
run_hook block "env MIX_ENV=test mix ecto.drop"
run_hook block "mix do ecto.drop"
run_hook block "mix do ecto.reset"
run_hook block "mix do ecto.drop, ecto.create"
run_hook block "mix  ecto.reset"  # double space

# Anchor bypasses: leading whitespace / subshell wrapper. MUST block.
run_hook block "$(printf '\tmix ecto.drop')"
run_hook block "  mix ecto.reset"
run_hook block "  MIX_ENV=test mix ecto.reset"
run_hook block "(mix ecto.drop)"
run_hook block "( mix ecto.reset )"
run_hook block "(cd app && mix ecto.drop)"

run_hook allow "mix ecto.migrate"
run_hook allow "mix ecto.rollback --step 1"
run_hook allow "mix ecto.gen.migration add_users"
run_hook allow "MIX_ENV=test mix ecto.migrate"
run_hook allow "mix do ecto.migrate, test"
run_hook allow 'echo "do not run mix ecto.reset" && mix test'  # scan-past
run_hook allow 'echo "never MIX_ENV=test mix ecto.reset" && mix test'  # quoted env-prefix
run_hook allow 'echo "(mix ecto.drop)" && mix test'  # quoted, paren-wrapped

echo ""
echo "── ecto.drop of a MIX_TEST_PARTITION test database ─────────────"

# The exact partition drop asks the user (never allows) when every database in
# config/test.exs reads MIX_TEST_PARTITION and the mode shows prompts.
DB_LINE='config :app, App.Repo, database: "app_test#{System.get_env("MIX_TEST_PARTITION")}"'
export HOOK_MODE=default
# Without config/test.exs reading MIX_TEST_PARTITION the suffix would not
# change the database name: deny.
run_hook block "MIX_ENV=test MIX_TEST_PARTITION=w1 mix ecto.drop"
mkdir -p "$TMP/config"
echo 'config :app, App.Repo, database: "app_test"' > "$TMP/config/test.exs"
run_hook block "MIX_ENV=test MIX_TEST_PARTITION=w1 mix ecto.drop"
printf '%s\n' "import Config" "$DB_LINE" > "$TMP/config/test.exs"
run_hook ask "MIX_ENV=test MIX_TEST_PARTITION=w1 mix ecto.drop"
run_hook ask "MIX_ENV=test MIX_TEST_PARTITION=feature_x-2 mix ecto.drop --quiet"
run_hook ask "  MIX_ENV=test MIX_TEST_PARTITION=w1 mix ecto.drop  "
for mode in acceptEdits auto plan; do
  HOOK_MODE=$mode run_hook ask "MIX_ENV=test MIX_TEST_PARTITION=w1 mix ecto.drop"
done
# Modes where an "ask" may never reach a person, or no mode at all: deny.
for mode in bypassPermissions dontAsk bogus; do
  HOOK_MODE=$mode run_hook block "MIX_ENV=test MIX_TEST_PARTITION=w1 mix ecto.drop"
done
HOOK_MODE='' run_hook block "MIX_ENV=test MIX_TEST_PARTITION=w1 mix ecto.drop"
run_hook block "mix ecto.drop"                                     # no partition
run_hook block "MIX_TEST_PARTITION=w1 mix ecto.drop"               # dev env
run_hook block "MIX_ENV=dev MIX_TEST_PARTITION=w1 mix ecto.drop"
run_hook block "MIX_ENV=test MIX_TEST_PARTITION= mix ecto.drop"    # empty suffix
run_hook block "MIX_ENV=test MIX_TEST_PARTITION=w1 mix ecto.reset"
run_hook block "MIX_ENV=test MIX_TEST_PARTITION=w1 mix ecto.drop -r Other.Repo"
run_hook block "MIX_ENV=test MIX_TEST_PARTITION=w1 mix ecto.drop && mix ecto.drop"
run_hook block "MIX_ENV=test MIX_TEST_PARTITION=w1 mix ecto.drop; mix ecto.drop"
run_hook block "cd app && MIX_ENV=test MIX_TEST_PARTITION=w1 mix ecto.drop"
run_hook block "MIX_ENV=test MIX_TEST_PARTITION=\$(whoami) mix ecto.drop"
run_hook block "$(printf 'MIX_ENV=test MIX_TEST_PARTITION=w1 mix ecto.drop\nmix ecto.drop')"
# A second repo without the suffix shares one database across partitions.
printf '%s\n' "$DB_LINE" 'config :app, App.Other, database: "other_test"' > "$TMP/config/test.exs"
run_hook block "MIX_ENV=test MIX_TEST_PARTITION=w1 mix ecto.drop"
# The suffix only in a comment does not count.
printf '%s\n' '# database: "app_test#{System.get_env("MIX_TEST_PARTITION")}"' \
  'config :app, App.Repo, database: "app_test"' > "$TMP/config/test.exs"
run_hook block "MIX_ENV=test MIX_TEST_PARTITION=w1 mix ecto.drop"
# A url: can name another database whatever database: says.
printf '%s\n' "$DB_LINE" 'config :app, App.Repo, url: System.get_env("DATABASE_URL")' > "$TMP/config/test.exs"
run_hook block "MIX_ENV=test MIX_TEST_PARTITION=w1 mix ecto.drop"
# A runtime.exs test branch can override the repo config.
printf '%s\n' "$DB_LINE" > "$TMP/config/test.exs"
printf '%s\n' 'if config_env() == :test do' '  config :app, App.Repo, url: System.fetch_env!("TEST_DB")' 'end' > "$TMP/config/runtime.exs"
run_hook block "MIX_ENV=test MIX_TEST_PARTITION=w1 mix ecto.drop"
rm -f "$TMP/config/runtime.exs"
# The config is read from the directory the command runs in (hook input cwd).
mkdir -p "$TMP/apps/web/config"
touch "$TMP/apps/web/mix.exs"
echo 'config :web, Web.Repo, database: "web_test"' > "$TMP/apps/web/config/test.exs"
HOOK_CWD="$TMP/apps/web" run_hook block "MIX_ENV=test MIX_TEST_PARTITION=w1 mix ecto.drop"
printf '%s\n' "$DB_LINE" > "$TMP/apps/web/config/test.exs"
echo 'config :app, App.Repo, database: "app_test"' > "$TMP/config/test.exs"
HOOK_CWD="$TMP/apps/web" run_hook ask "MIX_ENV=test MIX_TEST_PARTITION=w1 mix ecto.drop"
unset HOOK_MODE
rm -rf "$TMP/config" "$TMP/apps"

echo ""
echo "── MIX_ENV=prod mix (Elixir-only) ───────────────────────────────"

# Build-only steps are allowed under MIX_ENV=prod; every other task is denied.
# Pattern kills and script scanning are covered by
# scripts/tests/test_block_dangerous_ops.py, which also runs this suite.
run_hook block "MIX_ENV=prod mix ecto.migrate"
run_hook block "MIX_ENV=prod mix phx.server"
run_hook block "cd app && MIX_ENV=prod mix ecto.migrate"

# Env-prefix / spacing bypasses (deep-audit 2026-07-03): MUST block
run_hook block "env MIX_ENV=prod mix ecto.migrate"
run_hook block "MIX_ENV=prod  mix ecto.migrate"  # double space
run_hook block "FOO=1 MIX_ENV=prod mix run priv/repo/seeds.exs"
run_hook block "MIX_ENV=prod PORT=4000 mix phx.server"

# Anchor bypasses: leading whitespace / subshell wrapper. MUST block.
run_hook block "$(printf '\tMIX_ENV=prod mix ecto.migrate')"
run_hook block "  MIX_ENV=prod mix ecto.migrate"
run_hook block "(MIX_ENV=prod mix ecto.migrate)"
run_hook block "( env MIX_ENV=prod mix phx.server )"

# The same forms running a build step: MUST allow
run_hook allow "MIX_ENV=prod mix release"
run_hook allow "MIX_ENV=prod mix compile"
run_hook allow "cd app && MIX_ENV=prod mix release"
run_hook allow "env MIX_ENV=prod mix release"
run_hook allow "MIX_ENV=prod  mix release"  # double space
run_hook allow "FOO=1 MIX_ENV=prod mix compile"
run_hook allow "MIX_ENV=prod PORT=4000 mix release"
run_hook allow "$(printf '\tMIX_ENV=prod mix release')"
run_hook allow "(MIX_ENV=prod mix release)"
run_hook allow "( env MIX_ENV=prod mix release )"

run_hook allow "MIX_ENV=dev mix compile"
run_hook allow "MIX_ENV=test mix test"
run_hook allow 'echo "never use MIX_ENV=prod mix in dev" && mix compile'  # scan-past
run_hook allow 'echo "env MIX_ENV=prod mix release is for CI" && mix test'  # quoted env form
run_hook allow 'echo "(MIX_ENV=prod mix release)" && mix test'  # quoted, paren-wrapped

# Without mix.exs: MUST allow even for prod (cross-project bleed guard from #55)
unset CLAUDE_PROJECT_DIR
TMP2=$(mktemp -d)
export CLAUDE_PROJECT_DIR="$TMP2"
run_hook allow "MIX_ENV=prod mix ecto.migrate"
run_hook allow "mix ecto.reset"
rm -rf "$TMP2"

echo ""
echo "────────────────────────────────────────────────────────────────"
echo "Passed: $PASS"
echo "Failed: $FAIL"

if (( FAIL > 0 )); then
  echo ""
  echo "Failed cases:"
  for c in "${FAILED_CASES[@]}"; do
    echo "  $c"
  done
  exit 1
fi

exit 0
