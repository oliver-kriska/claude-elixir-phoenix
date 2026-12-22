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

Passing suites collapse to `mix test: all pass`. Runs with `==> app` banners
keep per-app results because one green app can hide another app's failure.

## When to use

- **Long sessions** — `/phx:work` or `/phx:full` hitting context limits from mix output
- **Debugging loops** — `/phx:investigate` retrying `mix compile`/`mix test` repeatedly
- **Dialyzer-heavy projects** — `mix dialyzer` output dominates the transcript

## Iron Laws

1. **NEVER strip critical signals** — compile errors (`** (CompileError)`,
   `== Compilation error in`), test failures (`FAILURES`, `Result: 1/2 passed`,
   `Failed:`), dialyzer warnings, and project stack frames with `file:line`
   MUST remain visible. Always check the exit code, even after a green summary.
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

Use `${CLAUDE_SKILL_DIR}/references/rtk-filters.toml`. Its `mix-test` rule
recognizes both `Result: 2 passed` and `Result: 2 passed (1 doctest, 1 test)`
on Elixir 1.20, plus earlier `0 failures` summaries.

If the global file does not exist yet:

```bash
case "$(uname -s)" in
  Darwin) GLOBAL="$HOME/Library/Application Support/rtk/filters.toml" ;;
  Linux) GLOBAL="${XDG_CONFIG_HOME:-$HOME/.config}/rtk/filters.toml" ;;
esac
(umask 077 && mkdir -p "$(dirname "$GLOBAL")" && cp -n "${CLAUDE_SKILL_DIR}/references/rtk-filters.toml" "$GLOBAL")
```

For upgrades, diff same-name filters too. Offer to merge the new `mix-test`
rules while preserving customizations. Check each worktree's `.rtk/filters.toml`:
a trusted local rule overrides the global one. Update stale copies with approval.

Trust the reviewed global file from a fresh directory so RTK cannot also
trust a project file:

```bash
trust_dir=$(mktemp -d) && (cd "$trust_dir" && rtk trust --yes) && rmdir "$trust_dir"
```

Trust is pinned to the file's sha256. Repeat after edits. For intentional
project overrides, review both files before running `rtk trust` in the project.
`rtk untrust` in any directory also revokes global trust.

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

Repeat `rtk mix test` in the affected worktree. For trusted project-local
overrides, `rtk verify` runs embedded `[[tests.*]]` fixtures.

### Step 4: Confirm Claude Code hook

In Claude Code, merge `rtk hook claude` into the existing `PreToolUse` Bash
hooks in `settings.json`. See `${CLAUDE_SKILL_DIR}/references/install.md` for
the snippet. Without the hook, prefix commands explicitly: `rtk mix test`.

## Customization

Add custom regex patterns to `strip_lines_matching` for project-specific noise
sources (e.g., third-party hex deps spamming stack traces). See the inline
example under `filters.mix-test` in `${CLAUDE_SKILL_DIR}/references/rtk-filters.toml`.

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
