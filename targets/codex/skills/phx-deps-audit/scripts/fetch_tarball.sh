#!/usr/bin/env bash
# scripts/fetch_tarball.sh — fetch real Hex tarballs into the local cache.
# Used by /phx:deps-vet (single-vet) and by calibration runs against the
# benign corpus; the offline smoke fixtures never call it.
#
# Usage:
#   bash scripts/fetch_tarball.sh phoenix 1.7.21 [sha256]
#   bash scripts/fetch_tarball.sh --batch batch.txt   # "<pkg> <version> [sha256]" per line
#   bash scripts/fetch_tarball.sh --prune  # drop tarballs >30 days old
#
# Cache layout:
#   ${AUDIT_TMPDIR}/corpus/<pkg>/<version>/
#     ├── <pkg>-<version>.tar          # raw Hex tarball
#     └── contents/                    # extracted source
#
# Soft dependency: requires a Mix project context for `mix hex.package fetch`.
# If invoked outside a Mix project, falls back to direct repo.hex.pm download.
#
# Authenticity: the outer tarball's SHA-256 must match an expected checksum,
# taken from the third argument, else the ./mix.lock entry (its last hash is
# the outer checksum), else the hex.pm release API. An audit that scanned
# bytes other than the ones `mix deps.get` installs would be worthless, so a
# missing or mismatched checksum fails the fetch and removes the download.

set -u

CACHE_ROOT="${HEX_AUDIT_CACHE:-${HOME}/.cache/phx-deps-audit/corpus}"
mkdir -p "${CACHE_ROOT}"

fail() { echo "fetch: $*" >&2; exit 1; }
info() { echo "fetch: $*" >&2; }

valid_name() { [[ "$1" =~ ^[a-z][a-z0-9_]*$ ]]; }
valid_version() { [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$ ]]; }
valid_sha() { [[ "$1" =~ ^[0-9a-f]{64}$ ]]; }

sha256_of() {
  local out
  out=$(shasum -a 256 "$1" 2>/dev/null) || out=$(sha256sum "$1" 2>/dev/null) || return 1
  printf '%s\n' "${out%% *}"
}

# expected_checksum PKG VER [GIVEN] prints the outer checksum to verify against.
expected_checksum() {
  local pkg="$1" ver="$2" given="${3:-}" line hash last=""
  if [ -n "${given}" ]; then
    given=$(printf '%s' "${given}" | tr 'A-F' 'a-f')
    valid_sha "${given}" || return 1
    printf '%s\n' "${given}"
    return 0
  fi
  if [ -f mix.lock ]; then
    line=$(grep -F "\"${pkg}\": {:hex, :${pkg}, \"${ver}\"," mix.lock | head -n 1)
    if [ -n "${line}" ]; then
      # Lock lines carry the inner checksum first and the outer one last;
      # older locks have only the inner one, so require two.
      local count=0
      for hash in $(printf '%s\n' "${line}" | grep -oE '[0-9a-f]{64}'); do
        count=$((count + 1))
        last="${hash}"
      done
      if [ "${count}" -ge 2 ]; then
        printf '%s\n' "${last}"
        return 0
      fi
    fi
  fi
  hash=$(curl -fsSL "https://hex.pm/api/packages/${pkg}/releases/${ver}" 2>/dev/null \
    | grep -oE '"checksum": *"[0-9a-f]{64}"' | head -n 1 | grep -oE '[0-9a-f]{64}')
  valid_sha "${hash:-}" || return 1
  printf '%s\n' "${hash}"
}

# safe_members TAR [z] fails on absolute paths, ".." segments and links.
safe_members() {
  local tarfile="$1" z="${2:-}" line name
  local listing names
  listing=$(tar "-t${z}vf" "${tarfile}" 2>/dev/null) || return 1
  names=$(tar "-t${z}f" "${tarfile}" 2>/dev/null) || return 1
  while IFS= read -r line; do
    case "${line}" in
      l* | h* | *" -> "* | *" link to "*) return 1 ;;
    esac
  done <<<"${listing}"
  while IFS= read -r name; do
    case "${name}" in
      /* | .. | ../* | */.. | */../*) return 1 ;;
    esac
  done <<<"${names}"
}

fetch_one() {
  local pkg="$1" ver="$2" given="${3:-}"
  valid_name "${pkg}" || fail "invalid package name: ${pkg}"
  valid_version "${ver}" || fail "invalid version for ${pkg}: ${ver}"
  local dest="${CACHE_ROOT}/${pkg}/${ver}"
  local tar="${dest}/${pkg}-${ver}.tar"
  if [ -d "${dest}/contents" ]; then
    info "cached: ${pkg} ${ver}"
    return 0
  fi

  local want
  want=$(expected_checksum "${pkg}" "${ver}" "${given}") \
    || fail "no verifiable checksum for ${pkg} ${ver} (pass one as the third argument)"

  mkdir -p "${dest}/contents"

  if command -v mix >/dev/null 2>&1 && [ -f mix.exs ]; then
    # In a Mix project — use the canonical tool, then verify the tarball it wrote.
    mix hex.package fetch "${pkg}" "${ver}" --output "${tar}" >/dev/null 2>&1 \
      || { rm -rf "${dest}"; fail "mix hex.package fetch failed for ${pkg} ${ver}"; }
  else
    local url="https://repo.hex.pm/tarballs/${pkg}-${ver}.tar"
    info "no mix project; falling back to direct download ${url}"
    curl -fsSL "${url}" -o "${tar}" \
      || { rm -rf "${dest}"; fail "curl failed for ${pkg} ${ver}"; }
  fi

  local got
  got=$(sha256_of "${tar}") || { rm -rf "${dest}"; fail "cannot hash ${tar}"; }
  [ "${got}" = "${want}" ] \
    || { rm -rf "${dest}"; fail "checksum mismatch for ${pkg} ${ver}: got ${got}, expected ${want}"; }

  safe_members "${tar}" \
    || { rm -rf "${dest}"; fail "unsafe member in ${pkg}-${ver}.tar"; }
  tar -xf "${tar}" --no-same-owner -C "${dest}/contents" \
    || { rm -rf "${dest}"; fail "tar extraction failed for ${pkg} ${ver}"; }
  # Hex inner archive is contents.tar.gz inside the outer tar
  if [ -f "${dest}/contents/contents.tar.gz" ]; then
    safe_members "${dest}/contents/contents.tar.gz" z \
      || { rm -rf "${dest}"; fail "unsafe member in ${pkg} ${ver} contents.tar.gz"; }
    tar -xzf "${dest}/contents/contents.tar.gz" --no-same-owner -C "${dest}/contents/" \
      || { rm -rf "${dest}"; fail "inner contents.tar.gz extraction failed"; }
  fi
  info "fetched: ${pkg} ${ver} (sha256 verified)"
}

prune() {
  # Drop tarballs older than 30 days (cache TTL).
  find "${CACHE_ROOT}" -type d -mtime +30 -exec rm -rf {} + 2>/dev/null || true
  info "pruned entries older than 30 days"
}

main() {
  case "${1:-}" in
    --prune) prune ;;
    --batch)
      [ -f "${2:-}" ] || fail "batch file not found: ${2:-}"
      while IFS=' ' read -r pkg ver sum; do
        [ -z "${pkg}" ] && continue
        [[ "${pkg}" =~ ^# ]] && continue
        ( fetch_one "${pkg}" "${ver}" "${sum:-}" ) || info "skipped ${pkg} ${ver}"
      done <"$2"
      ;;
    '')
      fail "usage: fetch_tarball.sh <pkg> <version> [sha256] | --batch <file> | --prune"
      ;;
    *)
      [ -n "${2:-}" ] || fail "version required"
      fetch_one "$1" "$2" "${3:-}"
      ;;
  esac
}

main "$@"
