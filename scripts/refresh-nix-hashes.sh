#!/usr/bin/env bash
# refresh-nix-hashes.sh — re-derive the fixed-output hashes `flake.nix` pins.
#
# Upstream ARTEX (BaaRai/ARTEX) bumps `web/package-lock.json` and `go.sum` on its
# own schedule. This fork builds upstream's tree, so both hashes go stale without
# anyone touching this repo:
#
#     nix/vendorHash     <- go.sum                 (.#artex.goModules)
#     nix/npm-deps.hash  <- web/package-lock.json  (.#web.npmDeps)
#
# Building with a stale hash fails with
#
#     error: hash mismatch in fixed-output derivation '...':
#              specified: sha256-<old>
#                  got:   sha256-<new>
#
# so the correct value is printed by the failing build itself. This script runs
# the build, scrapes that `got:` line, writes it over the hash file and stages
# the result (a flake reads *staged* content of tracked files). Two rounds,
# because fixing one hash re-evaluates the shared flake inputs.
#
# Usage:
#   scripts/refresh-nix-hashes.sh             # refresh, print what changed
#   scripts/refresh-nix-hashes.sh --check     # exit 1 if a hash is stale, change nothing
#   scripts/refresh-nix-hashes.sh --list      # print "<hash-file>:<overlay-path>" for
#                                             # each hash the last refresh touched
#
# `--list` reads the record the last refresh wrote, because by then the hashes it
# changed are no longer stale and a second refresh would legitimately find
# nothing to do. It rebuilds nothing.
#
# Exit status:
#   0  hashes are (now) current
#   1  --check found a stale hash
#   1  the build failed for a reason other than a stale hash
#
# Environment:
#   ARTEX_HASH_ATTRS        space-separated "<attr>:<hash-file>:<overlay-path>" triplets
#   ARTEX_HASH_STATE_FILE   where a refresh records what it changed
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo_root"

# <attr>:<hash-file-in-the-result-tree>:<path-on-the-overlay-branch>. The two
# paths differ because the overlay keeps everything under `overlay/`. Keep this
# in sync with the `overlay_paths` map in scripts/sync-upstream.sh.
attrs_default='.#artex.goModules:nix/vendorHash:overlay/nix/vendorHash .#web.npmDeps:nix/npm-deps.hash:overlay/nix/npm-deps.hash'
attrs=${ARTEX_HASH_ATTRS:-$attrs_default}

state_file=${ARTEX_HASH_STATE_FILE:-${TMPDIR:-/tmp}/artex-refresh-nix-hashes.state}

mode=refresh
case "${1-}" in
  "") ;;
  --check) mode=check ;;
  --list) mode=list ;;
  -h | --help)
    sed -n '2,39p' "${BASH_SOURCE[0]}" | sed -e 's/^# \{0,1\}//'
    exit 0
    ;;
  *)
    echo "refresh-nix-hashes: unknown argument: $1" >&2
    exit 2
    ;;
esac

# `--list` only reports; it must not touch the record or the tree.
if [ "$mode" = list ]; then
  [ -s "$state_file" ] && cat "$state_file"
  exit 0
fi

command -v nix >/dev/null 2>&1 || {
  echo "refresh-nix-hashes: nix not found" >&2
  exit 1
}

changed=()
# A refresh run starts a fresh record; --check leaves any existing one alone.
[ "$mode" = refresh ] && : >"$state_file"

# refresh <attr> <hash-file> <overlay-path>
# Returns 0 when the hash is current (or was refreshed), 2 when --check found it
# stale, and exits when the build fails for an unrelated reason.
refresh() {
  local attr="$1" file="$2" overlay_path="$3" log got
  if log=$(nix build "$attr" --no-link --print-out-paths 2>&1); then
    return 0
  fi
  got=$(printf '%s\n' "$log" | sed -n 's/^ *got: *\(sha256-[A-Za-z0-9+/=]*\)$/\1/p' | tail -1)
  if [ -z "$got" ]; then
    printf '\033[31m[x]\033[0m %s: build failed for a reason other than a stale hash:\n' "$file" >&2
    printf '%s\n' "$log" >&2
    exit 1
  fi
  if [ "$mode" = check ]; then
    printf '\033[33m[!]\033[0m %s is stale: %s -> %s\n' "$file" "$(cat "$file")" "$got" >&2
    return 2
  fi
  printf '\033[36m[*]\033[0m %s: %s -> %s\n' "$file" "$(cat "$file")" "$got" >&2
  printf '%s\n' "$got" >"$file"
  git add -f "$file"
  changed+=("$file")
  # Both paths, colon-separated: the caller has to read the new value from the
  # result tree ($file) and write it to the overlay branch ($overlay_path).
  # Deduplicated, because round 2 can legitimately refresh the same file again.
  grep -qxF "$file:$overlay_path" "$state_file" 2>/dev/null ||
    printf '%s:%s\n' "$file" "$overlay_path" >>"$state_file"
}

# Two rounds: refreshing one hash re-evaluates the shared flake inputs, which can
# move the other. Round 2 confirms the result; it finishes as soon as a round
# changes nothing.
for _ in 1 2; do
  before=${#changed[@]}
  stale_in_round=0
  for entry in $attrs; do
    IFS=: read -r attr file overlay_path <<<"$entry"
    rc=0
    refresh "$attr" "$file" "$overlay_path" || rc=$?
    case "$rc" in
      0) ;;
      2) stale_in_round=1 ;; # --check: report every stale hash, one pass is enough
      *) exit "$rc" ;;
    esac
  done
  if [ "$mode" = check ]; then
    [ "$stale_in_round" -eq 0 ] || exit 1
    break
  fi
  [ "${#changed[@]}" -eq "$before" ] && break
done

if [ "${#changed[@]}" -eq 0 ]; then
  echo "refresh-nix-hashes: hashes are current"
else
  printf '\033[32m[+]\033[0m refreshed: %s\n' "${changed[*]}" >&2
fi
