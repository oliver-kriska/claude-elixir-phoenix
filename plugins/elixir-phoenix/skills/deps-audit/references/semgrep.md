# Semgrep ruleset — optional precision layer

Native rules (`rules-impl.md`) carry the high-severity detection load.
Semgrep is an **optional precision layer** that stacks on top —
findings from both sources merge into the same NDJSON stream and
flow through the differ + renderer.

## Iron Laws

1. **SOFT DEPENDENCY.** Elixir scanning needs the matching Semgrep Pro engine.
   If unavailable, report the layer as skipped, not clean. Never auto-install
   the engine or block the native audit on its absence.
2. **DEFENSE IN DEPTH, NOT REPLACEMENT.** Semgrep findings stack
   on native findings — they don't shadow them. A pattern caught by
   both layers shows up as two findings (with different `rule_id`
   namespaces), and the differ + ledger de-dup naturally.
3. **NO `--diff-depth`.** Semgrep's `--diff-depth N` flag is for
   git-diff scanning. We run on full unpacked tarballs and diff
   findings ourselves via `diff_findings.py`. Don't conflate.
4. **NORMALIZE TO PHASE 1 SHAPE.** Semgrep JSON output is parsed and
   coerced into the existing finding JSON shape — same field names,
   same severity vocabulary. The renderer doesn't know which layer a
   finding came from.

## Starter ruleset — `priv/semgrep/elixir-supply-chain.yaml`

Use the shipped YAML directly. `semgrep --validate --config` checks the
configuration, not whether the engine can parse Elixir or a rule matches the
intended calls. Test rule edits against both matching and non-matching code.

## Subprocess invocation

Use Semgrep's bundled `pysemgrep` entry point: unlike `semgrep scan
--pro-languages`, it does not try to install a missing engine.

```bash
run_semgrep() {
  local tarball_dir="$1" report
  command -v pysemgrep >/dev/null 2>&1 || {
    echo 'semgrep: skipped (needs Semgrep with the Elixir Pro engine).' >&2
    return 0
  }
  if ! report=$(pysemgrep scan --pro-languages \
    --config "${CLAUDE_SKILL_DIR}/priv/semgrep/elixir-supply-chain.yaml" \
    --json --metrics off "${tarball_dir}"); then
    echo 'semgrep: optional scan did not complete; continuing the native audit.' >&2
    return 0
  fi
  jq -r '.errors[]?.message' <<< "$report" >&2
  jq -c '.results[]?' <<< "$report" \
  | while IFS= read -r r; do
      # Normalize Semgrep JSON to Phase 1 finding shape.
      jq -n -c \
        --arg pkg "${PKG}" --arg version "${VER}" \
        --arg rule_id "$(echo "${r}" | jq -r '.check_id')" \
        --arg severity "$(echo "${r}" | jq -r '.extra.severity | ascii_downcase')" \
        --arg file "$(echo "${r}" | jq -r '.path')" \
        --argjson line "$(echo "${r}" | jq -r '.start.line')" \
        --arg snippet "$(echo "${r}" | jq -r '.extra.lines | .[0:200]')" \
        --arg message "$(echo "${r}" | jq -r '.extra.message')" \
        '{pkg:$pkg, version:$version, rule_id:("semgrep/" + $rule_id),
          severity: (if $severity == "error" then "block" elif $severity == "warning" then "warn" else "info" end),
          file:$file, line:$line, snippet:$snippet, message:$message}' \
      >> "${FINDINGS_FILE:-${AUDIT_TMPDIR}/findings.jsonl}"
    done
}
```

Note the `rule_id` namespacing: native rules use integers 1-8;
Semgrep rules use string prefixes (`semgrep/elixir-eval-string`).
The differ's polymorphic key extraction handles string rule_ids
via the `unknown` fallback path — a conservative high-entropy key
keeps Semgrep findings stable across re-runs.

## Severity mapping

| Semgrep severity | Phase 1 severity |
|------------------|------------------|
| ERROR | block |
| WARNING | warn |
| INFO | info |

## Performance

Semgrep typically runs in ~5 seconds per package for the 7-rule
starter set. On a 20-package audit run, that's 100s additional —
considered acceptable for the precision boost. Parallelism via
the `run_all_rules` master loop (rules are already backgrounded).

## When NOT to enable Semgrep

- CI environments where install adds >2 minutes — pin a Docker image
  in CI rather than installing fresh each run.
- Codebases with non-standard Elixir dialects (Phoenix LiveView
  HEEx templates inside `.ex` strings) — Semgrep's Elixir parser
  may stumble. Native rules don't care about embedded HEEx.

## Future ruleset growth

The starter set covers the highest-precision wins. Additions in
priority order:

1. Module-attribute persistence of decoded payloads (cross-line
   data-flow).
2. `:os.cmd` and `Port.open` in compile-time contexts.
3. ETF (Erlang term format) literal patterns in source.
4. `Cachex.put_or_create` with dynamic module names.

Each new rule MUST land alongside a synthetic fixture in
`lab/deps-audit/smoke-test/fixtures.d/` plus an entry in this file's table.
