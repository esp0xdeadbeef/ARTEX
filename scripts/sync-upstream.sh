#!/usr/bin/env bash
# sync-upstream.sh — keep this fork equal to upstream ARTEX `main`, plus our
# own Nix packaging.
#
# The result of every successful run is deterministic and linear:
#
#     commit  <- one commit on top of upstream/main
#     tree    = upstream/main tree without upstream's workflow files,
#               + the overlay branch's files, and nothing else
#
# Nothing is merged heuristically. Files we do not own are upstream's, full
# stop — local drift outside the overlay paths is discarded instead of hiding
# an already-diverged fork. The branch `nix-overlay` is the only place changes
# of ours are made (flake.nix, flake.lock, nix/, the flake CI workflows, this
# script). This script only reads that branch; it never commits to it.
#
# Upstream's `.github/workflows/*` files are deliberately never imported: the
# fork ships reviewed copies in the overlay (no `pull_request` triggers), and
# GITHUB_TOKEN cannot push workflow files (GitHub rejects any such push with
# "without `workflows` permission"). Importing a new upstream workflow would
# therefore fail every sync.
#
# It never fails silently. These exit non-zero with the tree left untouched:
#   * upstream cannot be fetched / has no `main`
#   * the overlay branch is missing or carries a file no mapping below names
#   * upstream and our history are unrelated (no common ancestor)
#   * `nix flake check` or `nix build .#artex .#web` fails (unless --no-verify)
#
# In GitHub Actions this runs from .github/workflows/sync-upstream.yml, hourly.
# Run it locally from a checkout of main (it needs the `upstream` and `origin`
# remotes, see nix/README.md).
#
# Usage:
#   scripts/sync-upstream.sh              # sync current branch
#   scripts/sync-upstream.sh --dry-run    # report drift / result; change nothing
#   scripts/sync-upstream.sh --no-verify  # skip the Nix build (CI runs it)
#
# Environment:
#   ARTEX_UPSTREAM_REMOTE   remote holding upstream   (default: upstream)
#   ARTEX_UPSTREAM_BRANCH   upstream branch           (default: main)
#   ARTEX_OVERLAY_REMOTE    remote holding overlay    (default: origin)
#   ARTEX_OVERLAY_BRANCH    branch with our Nix files (default: nix-overlay)
#   ARTEX_LOCAL_BRANCH      branch to update          (default: current branch)
#   ARTEX_SYNC_CHECK_CMD    command used by --verify  (default: the nix checks)
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo_root"

upstream_remote=${ARTEX_UPSTREAM_REMOTE:-upstream}
upstream_branch=${ARTEX_UPSTREAM_BRANCH:-main}
overlay_remote=${ARTEX_OVERLAY_REMOTE:-origin}
overlay_branch=${ARTEX_OVERLAY_BRANCH:-nix-overlay}
local_branch=${ARTEX_LOCAL_BRANCH:-$(git rev-parse --abbrev-ref HEAD)}

# Paths this fork owns, as "<source>:<destination>". Everything else in the
# tree is upstream's, byte for byte. The overlay branch keeps these as a flat
# directory at its root (see nix/README.md) so moving a file in the repo never
# invalidates the branch:
#
#   overlay/flake.nix          -> flake.nix
#   overlay/flake.lock         -> flake.lock
#   overlay/nix/               -> nix/
#   overlay/workflows/*.yml    -> .github/workflows/   (incl. upstream's ci/bot/release)
#   overlay/scripts/*.sh       -> scripts/
#
# Adding one means adding it here; a file the overlay carries but this list
# does not name is reported and ignored, never silently dropped in.
#
# `overlay/` exists only on the overlay branch; it is never part of the result
# tree, and the working copy has no such directory.
overlay_paths=(
  "overlay/flake.nix:flake.nix"
  "overlay/flake.lock:flake.lock"
  "overlay/nix:nix"
  "overlay/workflows/update-flake-lock.yml:.github/workflows/update-flake-lock.yml"
  "overlay/workflows/sync-upstream.yml:.github/workflows/sync-upstream.yml"
  # Upstream's own workflows, copied here so the fork controls their triggers:
  # this fork never runs `pull_request`. See overlay/workflows/ci.yml.
  "overlay/workflows/ci.yml:.github/workflows/ci.yml"
  "overlay/workflows/bot.yml:.github/workflows/bot.yml"
  "overlay/workflows/release.yml:.github/workflows/release.yml"
  "overlay/scripts/sync-upstream.sh:scripts/sync-upstream.sh"
  "overlay/scripts/refresh-nix-hashes.sh:scripts/refresh-nix-hashes.sh"
)

dry_run=0
verify=1
quiet=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) dry_run=1 ;;
    --no-verify) verify=0 ;;
    --quiet | -q) quiet=1 ;;
    -h | --help)
      sed -n '2,27p' "${BASH_SOURCE[0]}" | sed -e 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "sync-upstream: unknown argument: $arg" >&2
      exit 2
      ;;
  esac
done

info() { [ "$quiet" -eq 1 ] || printf '\033[36m[*]\033[0m %s\n' "$*"; }
ok() { [ "$quiet" -eq 1 ] || printf '\033[32m[+]\033[0m %s\n' "$*"; }
warn() { printf '\033[33m[!]\033[0m %s\n' "$*" >&2; }
die() {
  printf '\033[31m[x]\033[0m %s\n' "$*" >&2
  exit 1
}

git rev-parse --git-dir >/dev/null 2>&1 || die "not a git checkout"

# ── Refuse to run over in-progress work ─────────────────────────────────────
# Untracked files never matter (they cannot be part of a sync result). Modified
# files do — except the ones this fork owns: their content comes from the
# overlay branch anyway, so a local edit of e.g. scripts/sync-upstream.sh is
# replaced by the overlay's version rather than blocking every sync. An edit of
# an *upstream* file is real work: stop, it would be discarded.
untracked_safe_changes=""
while IFS= read -r path; do
  [ -n "$path" ] || continue
  owned=0
  for mapping in "${overlay_paths[@]}"; do
    [ "$path" = "${mapping#*:}" ] && { owned=1; break; }
  done
  if [ "$owned" -eq 1 ]; then
    untracked_safe_changes+=" $path"
  else
    die "working tree has uncommitted changes in $path; commit or stash them first
       (a sync result is upstream's tree, so this change would be discarded — nothing was changed)"
  fi
done < <(git status --porcelain --untracked-files=no | awk '{print $2}')
[ -z "$untracked_safe_changes" ] ||
  warn "ignoring local edits of overlay-owned files:$untracked_safe_changes (replaced by the overlay branch)"
if [ -d .git/rebase-merge ] || [ -d .git/rebase-apply ] || [ -f .git/MERGE_HEAD ]; then
  die "a rebase/merge is in progress; finish it first (nothing was changed)"
fi
[ "$(git rev-parse --is-shallow-repository)" = "false" ] ||
  die "shallow clone: 'git fetch --unshallow' first (nothing was changed)"

head_before=$(git rev-parse --verify HEAD)

# ── Fetch both sides ────────────────────────────────────────────────────────
git remote get-url "$upstream_remote" >/dev/null 2>&1 ||
  die "remote '$upstream_remote' does not exist. Add it once:
       git remote add $upstream_remote https://github.com/BaaRai/ARTEX.git"
git remote get-url "$overlay_remote" >/dev/null 2>&1 ||
  die "remote '$overlay_remote' does not exist (nothing was changed)"

for ref in "$upstream_remote/$upstream_branch" "$overlay_remote/$overlay_branch"; do
  remote=${ref%%/*}
  branch=${ref#*/}
  info "fetching $ref"
  git fetch --prune "$remote" "+refs/heads/$branch:refs/remotes/$ref" ||
    die "fetching '$remote' failed (nothing was changed)"
done

upstream_sha=$(git rev-parse --verify "refs/remotes/$upstream_remote/$upstream_branch^{commit}") ||
  die "no $upstream_remote/$upstream_branch"
overlay_sha=$(git rev-parse --verify "refs/remotes/$overlay_remote/$overlay_branch^{commit}") ||
  die "no $overlay_remote/$overlay_branch — push your Nix files there first (see nix/README.md)"

# ── Sanity: the two histories must be related ───────────────────────────────
merge_base=$(git merge-base "$upstream_sha" "$overlay_sha" 2>/dev/null || true)
[ -n "$merge_base" ] || die "upstream ($upstream_sha) and overlay ($overlay_sha) share no history.
       This fork was likely re-created with unrelated history; recreate the overlay
       branch on top of upstream/main: see nix/README.md (nothing was changed)"

# ── Compose the result tree: upstream + overlay paths ───────────────────────
tmp=$(mktemp -d)
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

# overlay_has <treeish> <path>: does the overlay carry this path at all?
overlay_has() { git cat-file -e "$1:$2" 2>/dev/null; }

missing=0
for mapping in "${overlay_paths[@]}"; do
  if ! overlay_has "$overlay_sha" "${mapping%%:*}"; then
    warn "overlay branch '$overlay_branch' has no ${mapping%%:*}"
    missing=1
  fi
done
[ "$missing" -eq 0 ] ||
  die "overlay branch '$overlay_branch' is incomplete — it must contain the whole of overlay/ (nothing was changed)"

# A file added to overlay/ without a mapping here would be dropped silently.
declared_src=("overlay/README.md" "overlay/CHANGELOG-overlay.md") # docs living on the overlay branch only
for mapping in "${overlay_paths[@]}"; do declared_src+=("${mapping%%:*}"); done
undelivered=""
while IFS= read -r path; do
  for src_path in "${declared_src[@]}"; do
    [ "$path" = "$src_path" ] && continue 2
    case "$path" in "$src_path"/*) continue 2 ;; esac
  done
  undelivered+="  $path"$'\n'
done < <(git ls-tree -r --name-only "$overlay_sha" -- overlay)
if [ -n "$undelivered" ]; then
  die "these files exist on '$overlay_branch' but no mapping in this script would
       place them in the result tree (nothing was changed):
$undelivered"
fi

GIT_INDEX_FILE="$tmp/index"
export GIT_INDEX_FILE
git read-tree "$upstream_sha"
# Drop upstream's workflow files before applying the overlay: only the reviewed
# copies in overlay/workflows/ belong in the fork, and GITHUB_TOKEN cannot push
# workflow changes anyway.
while IFS= read -r workflow; do
  git update-index --force-remove -- "$workflow"
done < <(git ls-tree -r --name-only "$upstream_sha" -- .github/workflows)
for mapping in "${overlay_paths[@]}"; do
  src_path=${mapping%%:*}
  dst_path=${mapping#*:}
  case "$dst_path" in
    */workflows/*) mode_blob=100644 ;;
    scripts/* | flake.nix | flake.lock) mode_blob=100755 ;; # shipped as executables
    *) mode_blob=100644 ;;
  esac
  if [ "$(git cat-file -t "$overlay_sha:$src_path")" = "blob" ]; then
    git update-index --add --cacheinfo "$mode_blob,$(git rev-parse "$overlay_sha:$src_path"),$dst_path"
  else
    # Directory: its content replaces whatever upstream has at that prefix.
    git ls-tree -r --name-only "$upstream_sha" -- "$dst_path" | while IFS= read -r stale; do
      git update-index --force-remove -- "$stale"
    done
    git ls-tree -r "$overlay_sha" -- "$src_path" | while read -r mode _type sha file; do
      rel=${file#"$src_path"/}
      git update-index --add --cacheinfo "$mode,$sha,$dst_path/$rel"
    done
  fi
done
new_tree=$(git write-tree)
unset GIT_INDEX_FILE

# Self-check: every workflow in the result tree must come from the overlay.
unexpected_workflows=$(git ls-tree -r --name-only "$new_tree" -- .github/workflows |
  grep -Fvx -f <(printf '%s\n' "${overlay_paths[@]#*:}") || true)
[ -z "$unexpected_workflows" ] ||
  die "internal error: result tree contains unowned workflow files:
$unexpected_workflows"

changed_paths=$(git diff-tree -r --name-status "$upstream_sha" "$new_tree")
old_paths=""
[ -n "$head_before" ] && old_paths=$(git diff-tree -r --name-status "$head_before" "$new_tree")

drifted=0
[ -n "$changed_paths" ] && drifted=1

# ── Report drift ────────────────────────────────────────────────────────────
drift_note=""
if [ -n "$old_paths" ]; then
  # Files that differ from the intended result: either our tree is stale
  # (upstream moved, or an overlay file was edited in the wrong place).
  drift_note=$(printf '%s\n' "$old_paths" | sed 's/^/      /' | awk 'NR<=40')
fi

if [ "$dry_run" -eq 1 ]; then
  if [ "$drifted" -eq 1 ]; then
    ok "drift from upstream ${upstream_sha:0:12} ($(git log -1 --format=%s "$upstream_sha")):"
    printf '%s\n' "$changed_paths" | sed 's/^/      /' | awk 'NR<=40'
  elif [ -n "$old_paths" ]; then
    ok "upstream in sync; ours differs from the computed tree:"
    printf '%s\n' "$drift_note"
  else
    ok "up to date with upstream ${upstream_sha:0:12}"
  fi
  exit 0
fi

# ── Build the commit ────────────────────────────────────────────────────────
# History follows upstream: the result is one commit whose parent is upstream's
# tip — or upstream's tip itself when the overlay adds no file. That keeps
# `git push` a fast-forward and, above all, keeps every upstream commit in our
# history, so the next sync is one comparison instead of guesswork.
if ! git merge-base --is-ancestor "$upstream_sha" "$head_before" 2>/dev/null; then
  # Only *non-sync* commits are real local work; our own "sync:" commits are
  # expected to be replaced by the next sync and are not worth a warning.
  ahead=$(git log --format=%s "$upstream_sha..$head_before" 2>/dev/null | grep -cv '^sync: ' || true)
  if [ "${ahead:-0}" != "0" ]; then
    warn "dropping $ahead local commit(s) not on upstream — the fork follows upstream:"
    git log --oneline "$upstream_sha..$head_before" | awk 'NR<=10' | sed 's/^/      /' >&2
    warn "changes worth keeping belong in the '$overlay_branch' overlay (owned paths:"
    printf '      %s\n' "${overlay_paths[@]#*:}" >&2
    warn "see nix/README.md)"
  fi
fi

on_target=0
[ "$(git rev-parse --abbrev-ref HEAD)" = "$local_branch" ] && on_target=1

if [ "$new_tree" = "$(git rev-parse "$head_before^{tree}")" ] &&
  git merge-base --is-ancestor "$upstream_sha" "$head_before" 2>/dev/null; then
  ok "already in sync: upstream ${upstream_sha:0:12}, tree identical"
  exit 0
fi

# Parent selection. Two cases, and only two:
#
#   1. Our branch already contains upstream's tip (the normal case: it holds a
#      previous "sync:" commit). The result is one commit *on top of it*, so
#      the push is a fast-forward — GitHub rejects anything else.
#   2. It does not (first sync, or upstream rewrote history). The result is one
#      commit on upstream's tip, so the fork keeps upstream's history and the
#      push needs a force — the script never forces; that case is a human
#      decision and it says so.
parent=$head_before
if ! git merge-base --is-ancestor "$upstream_sha" "$head_before" 2>/dev/null; then
  parent=$upstream_sha
  warn "our history does not contain upstream ${upstream_sha:0:12}: the result replaces
       $local_branch with a commit on upstream's tip (push will need --force-with-lease)"
fi

if [ "$new_tree" = "$(git rev-parse "$upstream_sha^{tree}")" ]; then
  new_commit=$upstream_sha
  info "result is exactly upstream ${upstream_sha:0:12} (the overlay differs in no path)"
else
  msg=$(printf 'sync: upstream %s + nix overlay %s\n\nupstream: %s\noverlay:  %s\n\nfiles: %s\n' \
    "${upstream_sha:0:12}" "${overlay_sha:0:12}" \
    "$(git log -1 --format='%s' "$upstream_sha")" "$(git log -1 --format='%s' "$overlay_sha")" \
    "$(printf '%s ' "${overlay_paths[@]#*:}")")
  # commit-tree needs an identity; a CI runner has none configured. Set one
  # explicitly so the same tree and message give the same commit everywhere.
  new_commit=$(
    GIT_AUTHOR_NAME="${ARTEX_SYNC_AUTHOR_NAME:-artex sync}" \
      GIT_AUTHOR_EMAIL="${ARTEX_SYNC_AUTHOR_EMAIL:-sync@artex.invalid}" \
      GIT_COMMITTER_NAME="${ARTEX_SYNC_AUTHOR_NAME:-artex sync}" \
      GIT_COMMITTER_EMAIL="${ARTEX_SYNC_AUTHOR_EMAIL:-sync@artex.invalid}" \
      git commit-tree "$new_tree" -p "$parent" -m "$msg"
  )
  info "result: ${new_commit:0:12} on top of ${parent:0:12}"
fi

# Apply it in place, verify, and restore on failure. HEAD is only "wrong" for
# the duration of the check; the branch ref is what gets moved at the end.
restore() { git reset --hard "$head_before" >/dev/null 2>&1 || true; }
git reset --hard "$new_commit" >/dev/null

# ── Verify: a sync that does not evaluate and build is not a sync ───────────
check_cmd=${ARTEX_SYNC_CHECK_CMD:-}
if [ "$verify" -eq 0 ]; then
  info "skipping verification (--no-verify)"
elif [ -n "$check_cmd" ]; then
  info "verifying: $check_cmd"
  if ! bash -c "$check_cmd" >"$tmp/check.log" 2>&1; then
    restore
    printf '\033[31m[x]\033[0m verification failed after sync (tree restored to %s):\n' "${head_before:0:12}" >&2
    tail -40 "$tmp/check.log" >&2
    exit 1
  fi
else
  if ! command -v nix >/dev/null 2>&1; then
    restore
    die "nix not found, so the synced tree cannot be verified (nothing was changed).
       Install nix, or pass --no-verify if you check elsewhere."
  fi
  for step in "nix flake check --no-build -L" "nix build --no-link -L .#artex .#web"; do
    info "verifying: $step"
    if ! $step >"$tmp/check.log" 2>&1; then
      restore
      printf '\033[31m[x]\033[0m %s failed after sync (tree restored to %s):\n' "$step" "${head_before:0:12}" >&2
      tail -60 "$tmp/check.log" >&2
      echo "    a fixed-output hash mismatch means nix/vendorHash or nix/npm-deps.hash needs a refresh" >&2
      exit 1
    fi
  done
fi

if [ "$on_target" -eq 0 ]; then
  git update-ref "refs/heads/$local_branch" "$new_commit" "$head_before"
  restore
  warn "branch '$local_branch' updated to ${new_commit:0:12}; HEAD stayed on $(git rev-parse --abbrev-ref HEAD)"
fi

ok "synced: upstream ${upstream_sha:0:12} + overlay ${overlay_sha:0:12} -> ${new_commit:0:12}"
