# Installing rtk

[rtk (Rust Token Killer)](https://github.com/rtk-ai/rtk) is a CLI proxy that
intercepts terminal commands, runs them, and filters output through TOML rules
before returning to the caller. For Claude Code, this means mix output gets
compressed *before* it reaches the transcript — the only architectural layer
where token savings are possible.

## Install

### macOS (homebrew)

```bash
brew install rtk-ai/tap/rtk
rtk --version    # filters verified with RTK 1.4.0
```

### Other platforms

See the [rtk README](https://github.com/rtk-ai/rtk#install) for Linux and
manual install options.

## Claude Code hook (required)

rtk only intercepts commands when its `PreToolUse` hook is registered in Claude
Code's `settings.json` (user `~/.claude/settings.json` or project
`.claude/settings.json`). Merge this entry into the existing hook list without
replacing other settings or duplicating `rtk hook claude`. It rewrites `mix X`
to `rtk mix X`:

```json
{
  "hooks": {
    "PreToolUse": [
      {
        "matcher": "Bash",
        "hooks": [
          {
            "type": "command",
            "command": "rtk hook claude"
          }
        ]
      }
    ]
  }
}
```

Restart Claude Code (or reload hooks) after editing `settings.json`. Verify with
a real `mix test` call inside a project where the hook is enabled.

## Global filter path and trust

Install filters globally so every git worktree inherits them without copying or
re-trusting per directory:

- **macOS**: `~/Library/Application Support/rtk/filters.toml`
  (rtk's own messages and template mention `~/.config/rtk/filters.toml`, which
  is **not** loaded on macOS)
- **Linux**: `${XDG_CONFIG_HOME:-$HOME/.config}/rtk/filters.toml`

Diff the bundled filters against existing ones, including same-name entries.
Offer to merge the updated `mix-test` rules without overwriting customizations.
Check each worktree for an older `.rtk/filters.toml` that overrides them.
Trust the reviewed global file in a fresh directory: `rtk trust --yes` also
trusts any local filter file in the working directory.

```bash
trust_dir=$(mktemp -d) && (cd "$trust_dir" && rtk trust --yes) && rmdir "$trust_dir"
```

Trust gotchas:

- Trust is pinned to the file's **sha256** — re-run `rtk trust --yes` after
  every edit.
- Running `rtk untrust` in **any** directory also revokes the global file's
  trust — never run it casually.
- For intentional project overrides, review both files and run `rtk trust`
  in the project after each edit. Check `rtk trust --list` for both paths.

## Verify filters

`rtk verify` does **not** run inline `[[tests.*]]` fixtures for the global
file. To confirm global filters are active, run a real command in a throwaway
`mix new` project:

```bash
probe=$(mktemp -d)
mix new "$probe/rtk_probe"
(cd "$probe/rtk_probe" && rtk mix test)   # expect: mix test: all pass
```

Then break one assertion in `test/rtk_probe_test.exs`, re-run `rtk mix test`,
and confirm the full failure block (assertion, code, left/right, stacktrace)
prints unchanged. Remove `"$probe"` afterward.

Run `rtk mix test` again in the affected worktree and check its exit status.
Runs with `==> app` banners keep individual summaries, even when all apps pass.
For trusted project-local `.rtk/filters.toml` overrides only:

```bash
rtk verify                              # run embedded [[tests.*]] fixtures
rtk verify --filter mix-test            # run fixtures for one filter only
rtk verify --filter mix-ash-codegen
```

## Measure the win

```bash
rtk gain                  # token savings summary
rtk gain --history        # per-command breakdown
rtk cc-economics          # spending vs savings analysis
```

Run after a week of normal usage to see actual reduction. Expected ranges
for Phoenix projects:

| Command | Typical compression | Big win cases |
|---------|-------------------:|---------------|
| `mix test` (passing) | 90%+ | Single-app runs without banners collapse to one line |
| `mix credo` (clean) | 95%+ | Clean runs collapse to one line |
| `mix dialyzer` (clean) | 95%+ | PLT progress disappears |
| `mix compile` (no warnings) | 70-90% | Worker-prefix noise stripped |
| `mix test` (failures) | 10-30% | Assertions and project stack frames stay visible |

## Telemetry

rtk has telemetry **disabled by default**. Verify in
`~/Library/Application Support/rtk/config.toml`:

```toml
[telemetry]
enabled = false
consent_given = false
```

Filters run locally. No command output, file paths, or filter content leaves
your machine.

## Disable / uninstall

To disable temporarily without uninstalling:

```bash
# Remove the `rtk hook claude` entry from settings.json, then restart Claude Code.
```

To uninstall:

```bash
brew uninstall rtk
rm -rf ~/Library/Application\ Support/rtk
rm -rf .rtk    # in any project that has one
```

## Troubleshooting

**Filter not applying**: check `rtk trust --list`, compare the command with
`match_command`, then repeat the probe above outside the project.

**Test fixtures fail after copying**: rtk uses Rust's regex crate which does
NOT support backreferences (`\1`, `\2`). If you wrote your own patterns, avoid
them.

**Want raw output for one command**: use RTK's bypass mode:

```bash
rtk bypass mix test
```
