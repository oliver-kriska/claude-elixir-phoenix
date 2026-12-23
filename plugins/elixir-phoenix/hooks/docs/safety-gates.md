# Safety Gates (`PreToolUse`)

Three hooks that run **before** a tool executes and can refuse it. These are the
only hooks in the plugin that stop an action outright — everything else advises
after the fact.

All three emit a deny as JSON `permissionDecision: "deny"` plus
`additionalContext`, never as a non-zero exit code. Claude Code 2.1.110+ keeps
`additionalContext` on a blocked tool call, so the reason and the safer
alternative survive into Claude's next turn instead of being lost — which is
what stops it from immediately retrying the same command.

| Script | Fires on | Can block? |
|---|---|---|
| `block-dangerous-ops.sh` | every `Bash` call | Yes — destructive commands |
| `deps-audit-gate.sh` | `Bash(*mix *)`, then only commands that fetch deps | Yes — unvetted dependency changes |
| `freeze-gate.sh` | `Edit` / `Write` / `NotebookEdit` | Yes — when a freeze is active |

---

## `block-dangerous-ops.sh`

Blocks four command shapes before they run, on the command line and in the local
scripts a command runs.

| Pattern | Gated on `mix.exs`? | Why |
|---|---|---|
| `mix ecto.reset` / `mix ecto.drop` | Yes | Destroys all data |
| Force push (`--force` / `-f`) | **No — global** | Rewrites remote history |
| `MIX_ENV=prod` with a task that is not a build step | Yes | Runs the app or its code with production config |
| Pattern kill naming a BEAM process (`pkill -f beam`) | Yes | Stops every Erlang VM on the machine, not only yours |
| A local script the command runs that holds any of these | Same as the step | The same step, one file away |

What you see instead of the command running:

```text
BLOCKED: Destructive database operation detected.
mix ecto.reset/drop will destroy all data. If intentional, run manually
outside Claude Code. Safer alternatives:
- mix ecto.rollback --step 1 (undo last migration)
- mix ecto.migrate (apply pending migrations)
```

The force-push block is deliberately **not** gated on `mix.exs` — history
rewriting is dangerous in any repo, so this one fires in your Rust and Python
projects too. Everything Elixir-specific stays gated.

### Test partition databases: ask, not allow

`mix test` with `MIX_TEST_PARTITION` set creates one database per suffix
(Phoenix's `config/test.exs` appends the suffix to the name), and nothing
drops them, so worktrees and parallel agents leave them behind (#164). The
exact command `MIX_ENV=test MIX_TEST_PARTITION=<suffix> mix ecto.drop
[--quiet]`, alone on one line, gets `permissionDecision: "ask"` instead of a
deny. The prompt names the directory and the `database:` line, and warns that
any other worktree or session using the same suffix shares that database.

The first version of #164 allowed the command outright. A hook can check the
config but not whose partition a suffix is: two worktrees that pick `w1` share
`app_test_w1`. So a person decides. It still denies when:

- the input's `permission_mode` is `bypassPermissions`, `dontAsk`, missing
  or unknown. Claude Code documents `ask` as a prompt in default and auto mode
  and as a denial in headless `-p` runs, but not what it does under
  `bypassPermissions`. `deny` holds in every mode;
- the host is Codex. The Codex build rewrites the script's `HOST` string, and
  Codex hooks are not documented to prompt on `ask`;
- `config/test.exs` in the directory the command runs in (the input's `cwd`)
  has no `database:` line, or any uncommented one lacks
  `System.get_env("MIX_TEST_PARTITION")`. A bare `ecto.drop` drops every repo
  in `:ecto_repos`, so one repo without the suffix would drop the shared test
  database;
- `test.exs` sets a `url:`, or `runtime.exs` has a `config_env() == :test`
  branch. Either can point the repo at a database `database:` doesn't name.

`ecto.reset` never asks.

### What it does not block

`--force-with-lease` is explicitly allowed. It refuses to clobber commits you
have not seen, which makes it the safe form. An earlier pattern
(`git push.*(--force|-f)\b`) accidentally caught it: in ERE, `\b` matches
between `e` and `-`, so the trailing hyphen satisfied the word boundary and the
whole flag matched. Fixed in issue #61.

Quoted mentions are also safe. A force-push string inside an `echo` does not
trigger, because the pattern only anchors at start-of-line or after a real shell
separator (`;`, `&`, `|`) — never after arbitrary mid-line whitespace.

### Leading-whitespace evasion

The start-of-line anchor is `^[[:space:](]*`, not a bare `^`. With a bare `^`, a
command preceded by a tab, by two spaces, or wrapped in a subshell paren all
executed while evading every deny. Claude Code shipped a fix for the same
padding-hides-the-command class of hole in its own permission prompts in
2.1.223; this hook was fixed 2026-08-10.

`(` is deliberately **not** added to the separator class `[;&|]`. Doing so would
make a parenthesised mention inside a quoted string match again, reintroducing
the false positive issue #61 removed. Only the start-of-line branch is widened.

Invisible Unicode padding (U+00A0 and friends) is intentionally out of scope:
the shell would treat the padded word as a command name that does not exist, so
it is not an execution path.

### Line continuations

The shell joins two lines at a trailing backslash, so `git push \` followed by
`--force` on the next line is a force push. The patterns match line by line and
missed it. The hook now checks the joined text as well as the original. Both
are needed: in `GIT_SSH=x \` followed by `git push --force`, only the original
has the push at the start of a line. A comment line that ends in a backslash
does not continue, so it is left as it is.

`MIX_ENV=prod` steps are the exception: they are judged only in the joined text.
On its own, the first line of `MIX_ENV=prod mix \` followed by `release` looks
like a mix call with no task, and up to v3.3.6 the hook blocked that build. To
keep the original's protection, a line that itself starts with `MIX_ENV=prod`
begins a new line in the joined text, so `sudo \` before it cannot hide it.

### `MIX_ENV=prod`: build steps only

Until 2026-10-14 the hook denied every `MIX_ENV=prod … mix …` command, while
its own deny message said "If building a release, this is expected." The rule
and the message disagreed. In a headless rewrite trial on that date, a session
then put `MIX_ENV=prod mix release` inside `scripts/release_smoke.sh` and ran
the script, which the hook never opened. That step is a build and is allowed
now, but a denied one in the same place would have run unchecked too (see
[Scripts the command runs](#scripts-the-command-runs)).

The rule now matches what the message promises: building a release under
`MIX_ENV=prod` is allowed, running anything is not, and the message lists both.

| Under `MIX_ENV=prod` | Result |
|---|---|
| `mix release`, `mix compile`, `mix deps.compile`, `mix assets.deploy`, `mix phx.digest` | Allowed |
| `mix deps.get --only prod` | Allowed. Plain `mix deps.get` is denied |
| `mix do A, B` / `mix do A + B` | Allowed only when every task in it is |
| Every other mix task: `mix ecto.migrate`, `mix run`, `mix phx.server`, `mix test`, bare `mix` | Denied |
| `iex` (`iex -S mix`, `iex -S mix phx.server`) | Denied |
| Another program (`MIX_ENV=prod make release`) | Not inspected, as before |

The allowed list is the build sequence of a Phoenix release Dockerfile
(`deps.get --only`, `deps.compile`, `assets.deploy`, `compile`, `release`)
plus `phx.digest`. A production migration runs from the release
(`bin/migrate`, `bin/APP eval`), not from `MIX_ENV=prod mix ecto.migrate` on a
developer machine, which would run against whatever database the production
config points at.

What you see:

```text
BLOCKED: MIX_ENV=prod mix ecto.migrate.
MIX_ENV=prod is allowed only for build steps:
- mix release, mix compile, mix deps.compile
- mix assets.deploy, mix phx.digest, mix deps.get --only prod
Every other mix task under MIX_ENV=prod, and iex, is denied: it runs
the app or its code with production config (mix ecto.migrate,
mix run, mix phx.server, iex -S mix). If intentional, run it
manually outside Claude Code.
```

### Pattern kills of BEAM processes

In the same trial, a session stopped a Phoenix dev server it had started with
`pkill -f phx.server`, then `pkill -f beam`, and `/phx:work` ran
`pkill -f "mix phx.server"`. A pattern kill matches every process on the
machine: the developer's own Phoenix servers, IEx shells and ElixirLS, which
are all BEAM VMs. Nothing in the phx hooks stopped it.

Denied: `pkill` or `killall`, with any flags (`-f`, `-9`, `-u`), whose
arguments name `beam`, `beam.smp`, `erl`, `erlang`, `epmd`, `elixir`, `iex`,
`mix` or `phx.server`. Also denied: the two `pgrep` rewrites of the same kill,
`kill $(pgrep -f beam)` and `pgrep -f beam | xargs kill`, because they are what
a model reaches for once `pkill` is refused.

A name matches as a whole word, case-insensitively. `pkill perl` and
`pkill -f mix_tool` pass; `pkill -f Elixir.MyApp` and `killall beam.smp` are
denied.

Allowed: `kill PID`, `kill "$pid"`, `kill -0 PID`, `kill %1`, `pkill -P PID`,
and pattern kills of anything else (`pkill -f webpack`).

The deny message gives the safe form: stop only the process you started, by
the PID you recorded when you started it.

```bash
mix phx.server > /tmp/phx.log 2>&1 &
pid=$!
# ... later
kill "$pid"
```

The check is gated on `mix.exs` like every other Elixir-specific branch, so
the force-push block stays the only global one.

### Scripts the command runs

A deny on the command line is easy to sidestep by moving the step into a file.
When the command runs a local script — `bash FILE`, `sh FILE`, `zsh FILE`,
`source FILE`, `. FILE`, `./FILE`, `../FILE` or `DIR/FILE.sh` — the hook greps
that file for all four checks above, and denies with the script path and line
number:

```text
BLOCKED: MIX_ENV=prod mix ecto.migrate in scripts/release_smoke.sh, line 12.
```

Relative paths resolve against the hook input's `cwd`. A file that does not
exist or cannot be read is skipped and the command runs: the scan fails open.
Comment lines and quoted mentions inside the script do not match, for the same
anchor reason as on the command line. Up to v3.3.7 the `ecto.reset`/`ecto.drop`
and force-push checks did not read scripts.

- The force-push check reads scripts in every project, like the command-line
  check. The other three need `mix.exs`.
- A test partition drop inside a script is denied, not asked: the prompt is only
  for a drop that runs alone.
- The hook does not follow the script's logic. A reset behind a `--reset` flag
  is denied even when the command does not pass the flag. Run such a script
  yourself with the `!` prefix.

A step split over lines with a trailing backslash is checked in its joined form
too, and the message names the line where the step starts. Joining is slower
than a plain `grep`, and a hook that times out lets the command run, so every
script is checked as written before any is joined. That first check leaves a
`MIX_ENV=prod` step that ends in a backslash to the joined one. Binaries and
files without a trailing backslash are never joined.

### What it does not catch

These are known gaps. Most would need the hook to track shell state or parse
quoting, and a PreToolUse gate sits in the latency of every Bash call.

- `export MIX_ENV=prod` followed by `mix ecto.migrate`, on the command line or
  in a script. Only a `MIX_ENV=prod` prefix on the same command counts, so
  `MIX_ENV=prod ./scripts/x.sh` running a plain `mix ecto.migrate` also passes.
- `bash -c "…"` and `sh -c "…"`. The inline command is quoted, and quoted text
  never matches.
- Release commands (`bin/APP eval`, `bin/APP rpc`). They do not use `MIX_ENV`.
- A PID looked up in one Bash call and killed in the next
  (`pid=$(pgrep -f beam)`, then `kill $pid`), and port-based kills
  (`lsof -ti :4000 | xargs kill`).
- A step after a shell keyword or brace on the same line
  (`if …; then git push --force; fi`, `{ mix ecto.reset; }`), on the command
  line or in a script.
- Other spellings of the same step: `sudo git push --force`,
  `git -C DIR push --force`, `git push -fu`, `git push origin +main`, and an
  `ecto.drop` that is not the first task of `mix do`.
- Script paths in quotes, after a `cd` in the same command, or with neither a
  `./` prefix nor a `.sh` suffix (`bin/dev`). Scripts called from a script are
  not read either.

### Fail-open contract

Every intentional deny goes through `emit_block` — JSON output plus **exit 0**.
Claude Code blocks a tool call only when a PreToolUse hook exits **2**; any
other non-zero exit is a non-blocking error and the command runs. The trap is
that bash itself exits 2 on a syntax error. The script once got corrupted by
merge-conflict markers, and **every Bash call in the session was blocked**.

`hooks.json` used to append `|| exit 0` to the command to fail open. The
Anthropic plugin directory rejects shell operators in hook commands, so the
command is now the bare quoted script path, and the guard moved into CI:
`test_hook_scripts_parse` runs `bash -n` on every hook script and rejects
merge-conflict markers, and the pre-commit hook runs shellcheck, so a broken
copy cannot ship.

For a while the script also parsed itself first (`bash -n` on its own path)
and stepped aside if that failed. The plugin directory blocks a hook script
that runs another path, so that self-check is gone: a copy corrupted on a
user's disk after install is no longer caught at runtime. The same rule is why
the script probes for `jq` with `jq --version` rather than `command -v jq`.

If `jq` is missing, the hook prints a notice to stderr and exits 0.

The script path is quoted because, before v3.1.2, a user whose plugin cache
path contained a space got a shell looking for a script named after the first
word; the command failed, and the force-push and destructive-`mix` blocks were
silently off.

**Never add a deny path that relies on a non-zero exit code.**

Both Bash gates also cover shell commands started by the **Monitor** tool. Since CC
2.1.314, Monitor commands reach `PreToolUse` as `tool_name: "Bash"` and match
`"if": "Bash(...)"` conditions (verified on 2.1.316). Such hooks can block or ask, but not
approve or rewrite. Keep the `tool_name == "Bash"` check. Don't add a separate `Monitor`
branch.

---

## `deps-audit-gate.sh`

Guards every mix command that fetches deps against supply-chain risk:
`mix deps.get`, `mix deps.update`, `mix deps.compile`, `mix igniter.install`,
and any `mix.exs` alias that runs one of them, such as Phoenix's `mix setup`. It is the enforcement arm of the `/phx:deps-audit` skill —
the skill does the deep scan, the hook keeps you from silently pulling in
something the scan flagged.

It is built as a tiered fast path, because a `PreToolUse` hook sits directly in
the latency of a command you run often:

| Tier | Budget | What runs |
|---|---|---|
| Tier 0 | <200 ms | Cache hit — `mix.lock` SHA matches `.claude/deps-audit/last-run.json`, previous audit passed, policy unchanged → skip Rule 1. Vouches for `mix.lock` only, never Rule 5 |
| Tier 1 | <2 s | Rule 1 (bidi/RLO control chars in `mix.lock`) + Rule 5 (new `git:` / `github:` / `path:` deps vs `origin/main`, cleared by a matching `hex_vet.exs` pin). Zero false positives, no network, no LLM |
| Tier 2 | opt-in | The full audit pipeline. **Not** chained from the hook — the budget is already spent by Tier 1. `:full` mode runs it from the skill body instead |

Rule 5 always runs. A dep added to `mix.exs` isn't in `mix.lock` until the
`mix deps.get` being judged adds it, so a lock-keyed cache can't vouch for it
(issue #160: an audit's cache hit let a new git dep through unseen). Each
non-Hex dep normalizes to a pin — `my_dep github:org/repo@tag:v1.0` — with
comments stripped and multi-line tuples joined, and the block message prints
`/phx:deps-vet <dep> <pin>` for each one. Before #160 the rule grepped lines
for `git:` / `path:`, so `github:` deps passed unseen.

### Which commands it judges

Until v3.2.2 the gate fired only on a literal `mix deps.*`, so `mix setup` — the
first command in every generated Phoenix README — fetched a new git dep with no
check. Now `hooks.json` fires the script on `Bash(*mix *)`, and the script
decides: the three `deps.*` tasks, `igniter.install`, and any alias in
`mix.exs` whose task list reaches one of them (comments stripped, up to three
alias levels). `mix do deps.get, compile` (or `+`-separated) is split and
each part judged the same way. Every other mix command exits at the first
check, silently. The `if` can't be narrower, because only `mix.exs` says what
an alias runs. Rule 5 reads a dep tuple written `{ :name, ... }` (space after
the brace) the same as `{:name, ...}`; before v3.2.4 the spaced form slipped
past it.

`mix igniter.install` adds the dep itself, so `mix.exs` has nothing new when
the hook runs. For `name@github:org/repo` (also `@git:`, `@path:`) arguments,
Rule 5 takes the pin from the argument instead.

### Long commands

The hook has a 5s timeout, and Claude Code runs the command when a hook doesn't
answer in time. A slow scan is therefore a bypass, not only a delay. Until
v3.3.4 the gate cut each `mix <task>` off the front of the whole command, which
is quadratic in bash: a 64 KB heredoc took about 3s, and 16 KB that repeated
`mix deps.update` took over 12s (#184). It now visits each word once, so the
time grows with the length of the command. Fixture 30 in
`lab/deps-audit/smoke-test/gate-test.sh` fails if a long command passes 5s.

Lines that end in a backslash are joined before the scan, as the shell does, so
`mix \` followed by `deps.get` on the next line is gated.

### Branch-pinned git deps

`mix deps.update` on a git dep pinned to a branch, or to no ref, pulls new
commits with no `mix.exs` change, and a vetted pin still matches: vetting
recorded the pin, not a commit. The gate doesn't block this. It allows the
command and passes Claude an `additionalContext` note naming each dep that will
move, the commit `mix.lock` holds now, and the `git -C deps/<name> log` command
to review what arrived. That note is the only JSON this gate emits; PreToolUse
stderr on exit 0 never reaches Claude.

### Policy modes

Read from `hex_vet.exs` → `policy.block_on_unvetted`:

| Value | Behavior |
|---|---|
| no ledger / `false` | Warn only, never blocks |
| `:new_only` | Blocks when the change *adds* an unvetted version. Default once a ledger exists; when inferred from a ledger without the key, the block message says so |
| `:strict` | Blocks on any Tier 1 finding |
| `:full` | `:strict` rules, and Tier 2 runs via the skill |
| `true` | Deprecated — treated as `:strict`, with a notice |

The parser strips Elixir line comments before matching and takes the **last**
uncommented match, mirroring Elixir's last-assignment-wins map-literal
semantics. Before the v3.0.1 hotfix it took `head -1` of the raw file, so a
commented-out example line could silently downgrade enforcement — failing open
in the worst possible direction.

### Escape hatches

```bash
PHX_SKIP_DEPS_AUDIT=1 claude         # skip the gate for the whole session
PHX_DEPS_AUDIT_BASE=origin/develop   # change the git ref for the new-dep diff
```

Both are read from the hook's own environment, which is Claude Code's. A
`PHX_SKIP_DEPS_AUDIT=1 mix deps.get` prefix on the judged command is ignored on
purpose: the block message goes to Claude, and a bypass Claude can type itself
would turn every block into advice. Inside a session, clear a block with
`/phx:deps-vet` (user-confirmed) or by having the user run the command with a
leading `!`.

Note this gate reports via **exit 2 + stderr**, not a JSON permission decision —
it predates the `emit_block` convention and surfaces findings as a message.

---

## `freeze-gate.sh`

An edit lock you switch on for a focused task. This is the on-demand,
skill-scoped hook pattern from Anthropic's "how we use skills": rather than a
permanent guard, it is one the `/phx:freeze` skill turns on and off.

Claude Code has no native skill-scoped hooks, so the state lives in a sentinel
file:

```text
$CLAUDE_PROJECT_DIR/.claude/.freeze
```

| Sentinel state | Effect |
|---|---|
| Missing | No-op. The hook is dormant, which is why it ships enabled |
| Present, empty | **All** `Edit` / `Write` / `NotebookEdit` denied — read-only investigation mode |
| Present, path lines | Only edits at or under a listed prefix are allowed |

Blank lines and `#` comments in the sentinel are ignored. Relative paths resolve
against the project root, and the edit target is normalized to an absolute path
before the prefix comparison, so a relative and an absolute reference to the
same file behave identically.

The deny text tells Claude not to retry, and that only the user can lift it:

```text
Edit freeze is active (edits limited to: lib/accounts test/accounts).
Do not retry this edit. The user must run '/phx:freeze off' to lift the lock,
or '/phx:freeze <dir>' to allow a directory.
```

The `/phx:freeze` skill writes the sentinel through **Bash**, never `Edit` or
`Write` — otherwise the gate would block the skill from turning itself off.

## Related

- [Code Quality](code-quality.md) — the advisory `PostToolUse` checks
- [Workflow State](workflow-state.md) — plan and compaction state hooks
- `/phx:deps-audit`, `/phx:deps-vet`, `/phx:freeze`
