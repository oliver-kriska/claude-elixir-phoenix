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
rtk --version    # verify (expect 0.39.0+)
```

### Other platforms

See the [rtk README](https://github.com/rtk-ai/rtk#install) for Linux and
manual install options.

## Claude Code hook (required)

rtk only intercepts commands when its `PreToolUse` hook is registered in Claude
Code's `settings.json` (user `~/.claude/settings.json` or project
`.claude/settings.json`). The hook runs `rtk hook claude` and rewrites `mix X`
to `rtk mix X` transparently:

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

Merge with any existing file instead of overwriting it. Then trust the global
file from a directory without `.rtk/`:

```bash
(cd /tmp && rtk trust --yes)
```

Trust gotchas:

- Trust is pinned to the file's **sha256** — re-run `rtk trust --yes` after
  every edit.
- Running `rtk untrust` in **any** directory also revokes the global file's
  trust — never run it casually.
- Keep project-local `.rtk/filters.toml` only for project-specific overrides; a
  project filter overrides a global filter of the same name.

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

For project-local `.rtk/filters.toml` overrides only:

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
| `mix test` (passing) | 90%+ | All-green runs collapse to one line |
| `mix credo` (clean) | 95%+ | Clean runs collapse to one line |
| `mix dialyzer` (clean) | 95%+ | PLT progress disappears |
| `mix compile` (no warnings) | 70-90% | Worker-prefix noise stripped |
| `mix test` (failures) | 10-30% | Failure blocks preserved verbatim |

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

**Filter not applying**: rtk only filters when the command matches a filter's
`match_command` regex. Check `rtk config show-filters` to list registered
filters in the current directory.

**Test fixtures fail after copying**: rtk uses Rust's regex crate which does
NOT support backreferences (`\1`, `\2`). If you wrote your own patterns, avoid
them.

**Want raw output for one command**: prefix with `command`:

```bash
command mix test    # bypasses rtk
```
