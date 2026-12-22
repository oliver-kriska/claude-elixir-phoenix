#!/usr/bin/env bash
# Issue #171: a non-mix command that mentions mix must not count as a mix failure.
# Run: bash plugins/elixir-phoenix/hooks/tests/mix-failure-hooks_test.sh
set -u

DIR="$(cd "$(dirname "$0")" && pwd)"
CRITIC="$DIR/../scripts/error-critic.sh"
HINTS="$DIR/../scripts/elixir-failure-hints.sh"
PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); printf '  \033[32m✓\033[0m %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  \033[31m✗\033[0m %s\n' "$1"; }

body() {
  awk '$0 == "# BEGIN mix_invocation" {p=1; next} $0 == "# END mix_invocation" {p=0; next} p' "$1"
}
if [[ -n "$(body "$CRITIC")" && "$(body "$CRITIC")" == "$(body "$HINTS")" ]]; then
  pass "both hooks share one matcher"
else
  fail "matcher blocks differ"
fi

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export TMPDIR="$TMP"

run() {
  jq -nc --arg e "$1" --arg s "$2" --arg c "$3" \
    '{hook_event_name:$e, session_id:$s, tool_input:{command:$c}, error:"** (Mix) failed"}' \
    | bash "$4"
}
ctx() {
  [[ -z ${1:-} ]] && return 0
  printf '%s' "$1" | jq -r '.hookSpecificOutput.additionalContext // empty'
}
keyfile() {
  local key
  key=$(printf '%s\n' "$2" | tr -c '[:alnum:]' '_')
  printf '%s/.claude-elixir-failures/%s/%s.count' "$TMPDIR" "$1" "$key"
}

# A non-mix command must not hint and must not create a counter.
ignore() {
  local id=$1 cmd=$2 label=$3 out c
  out=$(run PostToolUseFailure "$id" "$cmd" "$CRITIC")
  c=$(ctx "$out")
  out=$(run PostToolUseFailure "$id" "$cmd" "$HINTS")
  if [[ -z $c && -z $(ctx "$out") && ! -d $TMPDIR/.claude-elixir-failures/$id ]]; then
    pass "$label"
  else
    fail "$label"
  fi
}

REPRO=$'some-tool -- \'python3 - <<EOF\nprint("x")\nEOF\nmix format lib/a.ex\' ; false'
ignore repro "$REPRO" "quoted heredoc mentioning mix format does not count"
ignore heredoc $'cat <<EOF\nmix format lib/a.ex\nEOF' "heredoc body is not a mix command"
ignore quoted 'echo "do not run mix format"' "quoted mix format is not a command"
ignore later $'echo hello\nmix format\n' "mix on a later line does not count"
ignore chain "echo hello && mix test" "first segment is not mix"
ignore semicolon 'mix compile; grep -q nope lib/a.ex' "grep owns the exit status"
ignore pipe 'mix test | grep nope' "a pipeline can fail after mix succeeds"
ignore joined 'mix test&&false' "a later command may have failed"
ignore multiline $'mix test\nfalse' "later lines can fail"
ignore body $'mix test <<EOF\ninput\nEOF\nfalse' "a command follows the heredoc"
ignore quotedcd 'cd "x && mix test" && false' "quoted separators are not commands"
ignore arg 'env -u mix test' "an option value is not a command"

expect_key() {
  local id=$1 cmd=$2 key=$3
  run PostToolUseFailure "$id" "$cmd" "$CRITIC" >/dev/null
  if [[ -f $(keyfile "$id" "$key") ]]; then pass "$id"; else fail "$id: expected $key"; fi
}
expect_key rtk 'rtk mix test' 'mix test'
expect_key mise 'mise exec -- mix compile' 'mix compile'
expect_key direnv 'direnv exec . mix test' 'mix test'
expect_key timeout 'timeout 30s env MIX_ENV=test rtk mix test' 'MIX_ENV=test mix test'
expect_key quoted $'mix run -e \'\nraise "x"; IO.puts("|")\n\'' 'mix run'
expect_key comment "mix test # don't count mix format" 'mix test'
expect_key setup $'# run tests\ncd "web app"\nexport MIX_ENV=test\nmix test' 'MIX_ENV=test mix test'
expect_key continued $'cd app && \\\nmix test' 'mix test'
expect_key assignment $'MIX_ENV=test \\\n  mix test' 'MIX_ENV=test mix test'
expect_key task $'mix \\\n  test' 'mix test'
expect_key redirect 'mix test 2>&1' 'mix test'
expect_key unset 'env -u FOO mix test' 'mix test'

out=$(run PostToolUseFailure loop "mix test" "$CRITIC")
if [[ -z $(ctx "$out") ]]; then pass "attempt 1 is silent"; else fail "attempt 1 spoke"; fi
out=$(run PostToolUseFailure loop "mix test a_test.exs:3" "$CRITIC")
c=$(ctx "$out")
if [[ $c == *"REPEATED FAILURE"* && $c != *"DEBUGGING LOOP"* ]]; then pass "attempt 2 warns"; else fail "attempt 2"; fi
out=$(run PostToolUseFailure loop "mix test" "$CRITIC")
c=$(ctx "$out")
if [[ $c == *"DEBUGGING LOOP DETECTED"* && $c == *"mix test has failed 3 times"* ]]; then
  pass "attempt 3 names mix test"
else
  fail "attempt 3"
fi

run PostToolUseFailure cd1 "cd apps/web && mix test" "$CRITIC" >/dev/null
out=$(run PostToolUseFailure cd1 "cd apps/web && mix test" "$HINTS")
if [[ $(ctx "$out") == *"Test failure hints"* ]]; then pass "cd && mix test gets test hints"; else fail "cd hints"; fi
if [[ -f $(keyfile cd1 "mix test") ]]; then pass "cd && mix test keys as mix test"; else fail "cd key"; fi

out=$(run PostToolUseFailure env1 "env MIX_ENV=test mix compile" "$HINTS")
if [[ $(ctx "$out") == *"Compile failure hints"* ]]; then pass "env mix compile gets compile hints"; else fail "compile hints"; fi
run PostToolUseFailure env1 "env MIX_ENV=test mix compile" "$CRITIC" >/dev/null
if [[ -f $(keyfile env1 "MIX_ENV=test mix compile") ]]; then pass "MIX_ENV stays on the key"; else fail "MIX_ENV key"; fi

out=$(run PostToolUseFailure env2 'MIX_ENV="mix compile" rtk mix test' "$HINTS")
if [[ $(ctx "$out") == *"Test failure hints"* ]]; then pass "only the task selects hints"; else fail "task hints"; fi

out=$(run PostToolUseFailure time1 "time mix credo" "$HINTS")
if [[ $(ctx "$out") == *"Credo failure hints"* ]]; then pass "time mix credo gets credo hints"; else fail "credo hints"; fi

HEREDOC=$'mix test <<\'EOF\'\nmix format lib/a.ex\nEOF'
run PostToolUseFailure here "$HEREDOC" "$CRITIC" >/dev/null
if [[ -f $(keyfile here "mix test") ]]; then pass "mix test heredoc keys as mix test"; else fail "heredoc key"; fi
if [[ ! -f $(keyfile here "mix format") ]]; then pass "heredoc body is not keyed as mix format"; else fail "body key"; fi

run PostToolUseFailure reset "mix test" "$CRITIC" >/dev/null
run PostToolUseFailure reset "mix test" "$CRITIC" >/dev/null
run PostToolUse reset 'mix test; true' "$CRITIC" >/dev/null
if [[ -f $(keyfile reset "mix test") ]]; then pass "unrelated success keeps counter"; else fail "false reset"; fi
run PostToolUse reset "rtk mix test" "$CRITIC" >/dev/null
if [[ ! -f $(keyfile reset "mix test") ]]; then pass "success clears the mix test counter"; else fail "counter survived"; fi

if (( FAIL == 0 )); then printf '\033[32m%d passed\033[0m\n' "$PASS"; exit 0; fi
printf '\033[31m%d passed, %d failed\033[0m\n' "$PASS" "$FAIL"
exit 1
