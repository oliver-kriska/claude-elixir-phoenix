---
name: mix-compression
description: Reduce mix output noise (5-15% token savings) by installing rtk filters that compress mix test/credo/dialyzer/compile output before it reaches Claude. Use when long mix output floods context.
effort: low
---

# Mix Output Compression

Mix commands (`mix test`, `mix credo`, `mix dialyzer`, `mix compile`) emit
verbose, repetitive output that consumes context fast. This skill installs
[rtk](https://github.com/rtk-ai/rtk) — a CLI proxy that filters tool output
**before it lands in the transcript**.

The filters short-circuit happy paths to a single line (`mix test: all pass`)
while preserving full failure blocks, compile errors, and stack traces. Net win:
5-15% per-session token reduction on mix-heavy workflows.

## When to use

- **Long sessions** — `/phx:work` or `/phx:full` hitting context limits from mix output
- **Debugging loops** — `/phx:investigate` retrying `mix compile`/`mix test` repeatedly
- **Dialyzer-heavy projects** — `mix dialyzer` output dominates the transcript

## Iron Laws

1. **NEVER strip critical signals** — compile errors (`** (CompileError)`,
   `== Compilation error in`), test failures (`FAILURES`, `Result: 1/2 passed`,
   `Failed:`), dialyzer warnings, and stack traces with `file:line` MUST pass
   through unchanged
2. **Verify with a real command** — `rtk verify` skips global filters' inline
   tests; run `rtk mix test` in a throwaway `mix new` probe project (green and
   failing cases) before declaring global setup complete
3. **Never overwrite existing `filters.toml`** — diff and merge instead, and
   re-run `rtk trust --yes` after every edit (never run `rtk untrust` casually)

## Workflow

### Step 1: Detect rtk

```bash
which rtk && rtk --version
```

Read `${CLAUDE_SKILL_DIR}/references/install.md` if rtk is missing — covers
homebrew install + Claude Code `PreToolUse` hook setup.

### Step 2: Install globally (default)

Project-local `.rtk/filters.toml` is typically untracked or excluded via
`.git/info/exclude`, so git worktrees miss it and RTK tracks trust per absolute
path. Install to the global file instead:

- **macOS**: `~/Library/Application Support/rtk/filters.toml` (RTK messages say
  `~/.config/rtk/filters.toml`, which is not loaded on macOS)
- **Linux**: `${XDG_CONFIG_HOME:-$HOME/.config}/rtk/filters.toml`

Reference filters live at `${CLAUDE_SKILL_DIR}/references/rtk-filters.toml`
(covering `mix-test` including Elixir 1.20 `Result: N passed (` summaries,
`mix-credo`, `mix-dialyzer`, `mix-deps-get`, `mix-ecto-migrate`, `mix-compile`,
and Ash tasks).

If the global file does not exist yet:

```bash
# macOS
GLOBAL="$HOME/Library/Application Support/rtk/filters.toml"
# Linux: GLOBAL="${XDG_CONFIG_HOME:-$HOME/.config}/rtk/filters.toml"
mkdir -p "$(dirname "$GLOBAL")"
cp "${CLAUDE_SKILL_DIR}/references/rtk-filters.toml" "$GLOBAL"
```

If it already exists, diff both files and merge only missing filters. Then
trust the file from a directory **without** `.rtk/`:

```bash
(cd /tmp && rtk trust --yes)
```

Trust is pinned to the file's sha256 — re-run `rtk trust --yes` after every
edit. Do **not** run `rtk untrust` casually: running it in any directory also
revokes the global file's trust.

Use project-local `.rtk/filters.toml` only for project-specific overrides; a
project filter overrides a global filter with the same name.

### Step 3: Verify filters work

`rtk verify` does **not** run inline tests for global filters. Prove the global
setup is active with a real command in a throwaway `mix new` project:

```bash
probe=$(mktemp -d)
mix new "$probe/rtk_probe"
(cd "$probe/rtk_probe" && rtk mix test)   # expect: mix test: all pass
```

Break one assertion in `test/rtk_probe_test.exs`, re-run `rtk mix test`, and
confirm the full failure block (assertion, code, left/right, stacktrace) is
preserved. Delete `"$probe"` when done.

For project-local `.rtk/filters.toml` overrides, `rtk verify` runs embedded
`[[tests.*]]` fixtures.

### Step 4: Confirm Claude Code hook

Register `rtk hook claude` as a `PreToolUse` Bash hook in Claude Code's
`settings.json` so `mix X` rewrites transparently to `rtk mix X`. See
`${CLAUDE_SKILL_DIR}/references/install.md` for the snippet. Skip this step and
`mix` calls run unfiltered.

## Customization

Add custom regex patterns to `strip_lines_matching` for project-specific noise
sources (e.g., third-party hex deps spamming stack traces). See the inline
example in `${CLAUDE_SKILL_DIR}/references/rtk-filters.toml` lines 58-60.

## What this is NOT

- **Not a `PostToolUse` hook** — Claude Code's `PostToolUse` hooks fire after the
  tool result is in the transcript and cannot shrink it. rtk rewrites via a
  `PreToolUse` hook and filters at the subprocess layer (the only layer where
  transcript-shortening is possible).
- **Not project-analysis** — the bundled filter set is universal across Phoenix
  projects. No `mix.exs` inspection needed.
- **Not telemetry** — rtk has telemetry off by default (`enabled = false` in
  `config.toml`). Filters run locally, no data leaves the machine.

## References

- `${CLAUDE_SKILL_DIR}/references/rtk-filters.toml` — bundled filter set
- `${CLAUDE_SKILL_DIR}/references/install.md` — rtk install + Claude Code hook setup
- [rtk on GitHub](https://github.com/rtk-ai/rtk)
