# Differential CVE Pass

Phase 5 capability. The audit runs external CVE scanners against both
the OLD and NEW `mix.lock` and diffs the result, so the user learns
**what each dep update actually patched** — not just "no current
vulnerabilities."

## Why

`mix_audit` only sees the current lock. If a 25-package update closes
four CVEs disclosed in the last two weeks (real virgil example,
2026-05-12), the user just sees "No vulnerabilities found" — and never
learns they were exposed for up to 12 days. The differential pass
turns that into a security changelog.

## Architecture

```
mix_audit_diff (references/external-tools.md)
  ├─► run mix_audit against OLD mix.lock → cves_old.json
  └─► run mix_audit against NEW mix.lock → cves_new.json
                  │
                  ▼
         scripts/diff_cves.py
                  │
        ┌─────────┼──────────┐
        ▼         ▼          ▼
    patched  introduced  still_exposed
    (info)    (block)      (block)
                  │
                  ▼
       output-renderer.md headline:
       "🚨 N updates patched real CVEs"
```

## Lock-swap mechanics

Three strategies considered. We use **tmpdir copy** (option b).

| Option | Verdict |
|--------|---------|
| (a) `MIX_LOCKFILE` env var | Mix 1.18 has no such variable — rejected |
| **(b) tmpdir copy** | Chosen — simplest, no git state mutation |
| (c) `git worktree add` | Mutates `.git/`; branch state to clean up; rejected |

Implementation in `_mix_audit_run_with_lock` (external-tools.md):

```bash
tmpdir="$(mktemp -d -t deps-audit-XXXXXX)"
cp mix.exs config/* "${tmpdir}/"
cp "${OLD_LOCK_FILE}" "${tmpdir}/mix.lock"
( cd "${tmpdir}" && mix deps.audit --format json )
rm -rf "${tmpdir}"
```

Crucially, the real `mix.lock` is **never touched**. Iron Law #2
(non-mutating) holds.

`mix deps.audit` reads the lock and queries its locally-cached GHSA
advisory DB. It does **not** require `mix deps.get` to run — the
tmpdir copy works offline.

## CVE finding schema

Each finding emitted by `diff_cves.py` (NDJSON, one per line):

| Field | Type | Notes |
|-------|------|-------|
| `category` | `patched`/`introduced`/`still_exposed` | Set membership |
| `rule_id` | `"ext:mix-audit:diff"` | Distinct from `ext:mix-audit` |
| `severity` | `info`/`warn`/`block` | Per category × raw_severity |
| `ghsa_id` | `GHSA-xxxx-xxxx-xxxx` | Primary key |
| `cve_id` | `CVE-2026-12345` | Display only — may be absent |
| `package` | `decimal` | Primary key |
| `old_version` | `2.3.0` or `null` | Null when `introduced` |
| `new_version` | `3.1.0` or `null` | Null when `patched` |
| `severity_label` | `critical`/`high`/`moderate`/`low` | mix_audit raw |
| `title` | `"DoS via unbounded exponent"` | From advisory |
| `disclosed_at` | `"2026-05-07"` | ISO date or null |
| `exposure_days` | `5` | `today - disclosed_at` |
| `message` | `"decimal 2.3.0 → 3.1.0: CVE-... (high) — DoS"` | Pre-rendered |

## Severity per category

| Category | Raw severity | Final |
|----------|--------------|-------|
| `patched` | (any) | `info` |
| `introduced` | critical/high | `block` |
| `introduced` | moderate | `warn` |
| `still_exposed` | critical/high | `block` |
| `still_exposed` | moderate | `warn` |

`patched` is intentionally `info` — the update **is** the fix. The
renderer (`output-renderer.md`) lifts these to the headline section
despite their low severity, so the user sees the security changelog
before any other report content.

## Set key

`(ghsa_id, package)`. Version is deliberately NOT part of the key:
a CVE that affected OLD `decimal 2.3.0` and ALSO affects NEW
`decimal 2.4.0` is "still exposed" — the bump didn't address the CVE.

When the GHSA advisory has no ID (rare), we fall back to the CVE ID.
If neither is present, the entry is skipped (can't deduplicate).

## Caller flow

Run this Step 4 function body from the Mix project with a fresh `AUDIT_TMPDIR`.
Set `DIFF_CVES_SCRIPT` to the absolute path of [the bundled script](../scripts/diff_cves.py), resolving the link relative to this reference.

```bash
local tasks base lock_entry baseline
tasks=$(mix help --names) || return 3
if ! grep -Fxq 'deps.audit' <<< "$tasks"; then
  echo 'CVE scan skipped: mix_audit not installed' >&2
  _mix_audit_warn_cve_corpus_overlap >&2 || true
  return 0
fi
[[ -f mix.lock && -r mix.lock ]] || { echo 'Cannot read working mix.lock' >&2; return 3; }
base=$(git rev-parse --verify --end-of-options "${BASE_REF:-HEAD}^{tree}") || return 3
lock_entry=$(git ls-tree "$base" -- mix.lock) || return 3
if [[ -n "$lock_entry" ]]; then
  git show "${base}:./mix.lock" > "${AUDIT_TMPDIR}/lock.old" || return 3
  OLD_LOCK_FILE="${AUDIT_TMPDIR}/lock.old" NEW_LOCK_FILE=mix.lock mix_audit_diff || return 3
  baseline=(--old "${AUDIT_TMPDIR}/cves_old.json")
else
  # No lock in the base tree. Exit 1 can mean a scan with findings.
  LOCK_FILE=mix.lock MIX_AUDIT_OUT="${AUDIT_TMPDIR}/cves_new.json" mix_audit_run || [[ $? == 1 ]] || return 3
  baseline=(--no-old-lock)
fi

python3 "${DIFF_CVES_SCRIPT}" \
  "${baseline[@]}" \
  --new "${AUDIT_TMPDIR}/cves_new.json" \
  --out "${AUDIT_TMPDIR}/diff_cves.jsonl" \
  --summary || return 3
```

Render a diff only when this step produced `diff_cves.jsonl`. For a skipped scan, show the reason and continue the other checks.
On exit 3 report incomplete CVE coverage and leave `audit_passed` false.

## Disabling

`--no-differential` skips the diff pass and runs only single-state
`mix_audit_run` against the NEW lock (Phase 4 behavior). The CLI flag
maps to setting `DIFFERENTIAL=0` in the driver.

## Failure modes

| Failure | Behavior |
|---------|----------|
| Verified base tree has no `mix.lock` | `--no-old-lock`; treat NEW CVEs as `introduced` |
| No base tree (including a repository with no commits) | Exit 3; cannot verify the baseline |
| `mix_audit` not installed | Skip diff entirely (warn) |
| Tmpdir copy fails (no disk) | Surface error; DO NOT fall back to mutating real lock |
| GHSA cache stale | Emit freshness WARN; continue (results may miss new disclosures) |
| Expected scan file missing, unreadable, truncated, or lacking a vulnerability list | Exit 3; no CVE diff or "patched" headline |

## Related

- `external-tools.md` — `mix_audit_run` wrapper + `mix_audit_diff` driver
- `output-renderer.md` — security-changelog headline section
- `differential.md` — Phase 2 native-rule differential (file-scoped, distinct from this CVE pass)
- `../scripts/diff_cves.py` — the diff implementation
