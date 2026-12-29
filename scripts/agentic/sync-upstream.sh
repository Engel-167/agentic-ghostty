#!/usr/bin/env bash
# Integrate upstream Ghostty into the `agentic` branch.
#
#   scripts/agentic/sync-upstream.sh [REF]     merge REF into a sync branch
#   scripts/agentic/sync-upstream.sh --hooks   list upstream files we touch
#   scripts/agentic/sync-upstream.sh --verify  build + test the current sync branch
#   scripts/agentic/sync-upstream.sh --mirror  update origin/main = upstream/main
#
# REF defaults to the latest upstream release tag (vX.Y.Z). Use `main` to
# follow upstream's development branch instead.
#
# The merge happens on a throwaway `sync/<ref>` branch cut from `agentic`;
# after it builds and the agentic tests pass, fast-forward `agentic` to it.
# Merges (not rebases) keep the published `agentic` history intact, and
# git rerere remembers how recurring conflicts were resolved.
# See "Fork maintenance" in AGENTIC.md.
set -euo pipefail

UPSTREAM_URL=https://github.com/ghostty-org/ghostty.git
BRANCH=agentic
# Paths that belong to the fork; everything else is upstream's.
FORK_PATHS=(src/apprt/gtk/agentic AGENTIC.md scripts/agentic)
# Bundled font libraries clash with the ones GTK uses; see "Building".
SYS_FLAGS=(-fsys=fontconfig -fsys=freetype -fsys=harfbuzz)

cd "$(git rev-parse --show-toplevel)"

die() { echo "error: $*" >&2; exit 1; }
zig_cmd() { if command -v mise >/dev/null 2>&1; then mise exec -- zig "$@"; else zig "$@"; fi; }

ensure_upstream() {
  if ! git remote get-url upstream >/dev/null 2>&1; then
    git remote add upstream "$UPSTREAM_URL"
  fi
  git fetch --quiet --tags --prune upstream
}

hooks() {
  local base
  base=$(git merge-base "$BRANCH" upstream/main)
  local excludes=()
  for p in "${FORK_PATHS[@]}"; do excludes+=(":!$p"); done
  echo "Upstream files changed by the fork (vs $(git describe --tags --always "$base")):"
  git diff --stat "$base" "$BRANCH" -- . "${excludes[@]}"
}

finish() {
  local sync_branch=$1
  echo "==> Building and testing $sync_branch"
  zig_cmd build "${SYS_FLAGS[@]}"
  zig_cmd build test -Dtest-filter=agentic "${SYS_FLAGS[@]}"
  cat <<EOF

==> $sync_branch builds and passes the agentic tests.
Try it (zig build -Doptimize=ReleaseFast ${SYS_FLAGS[*]} && ./zig-out/bin/ghostty), then:
  git switch $BRANCH && git merge --ff-only $sync_branch && git push origin $BRANCH
  git branch -d $sync_branch
EOF
}

latest_release() {
  git tag --list 'v[0-9]*.[0-9]*.[0-9]*' --sort=-v:refname | grep -v -- '-' | head -n1
}

case "${1:-}" in
  -h|--help)
    sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'
    exit 0
    ;;
  --hooks)
    ensure_upstream
    hooks
    exit 0
    ;;
  --verify)
    current=$(git branch --show-current)
    case "$current" in sync/*) ;; *) die "not on a sync/* branch" ;; esac
    finish "$current"
    exit 0
    ;;
  --mirror)
    ensure_upstream
    git push origin upstream/main:refs/heads/main
    exit 0
    ;;
esac

[ -z "$(git status --porcelain --untracked-files=no)" ] || die "working tree has uncommitted changes"
ensure_upstream
git config rerere.enabled true
git config rerere.autoupdate true

ref=${1:-$(latest_release)}
[ -n "$ref" ] || die "no upstream release tag found"
case "$ref" in
  main) target=upstream/main ;;
  *) target=$ref ;;
esac
git rev-parse --verify --quiet "$target^{commit}" >/dev/null || die "unknown ref: $ref"

if git merge-base --is-ancestor "$target" "$BRANCH"; then
  echo "$BRANCH already contains $ref"
  exit 0
fi

sync_branch="sync/${ref//\//-}"
echo "==> Merging $ref ($(git rev-list --count "$BRANCH..$target") new upstream commits) into $sync_branch"
git switch --quiet -C "$sync_branch" "$BRANCH"

if ! git merge --no-ff --no-edit -m "Merge upstream $ref into $BRANCH" "$target"; then
  echo
  echo "Conflicts (rerere already applied any resolutions it remembers):"
  git diff --name-only --diff-filter=U | sed 's/^/  /'
  cat <<EOF

Resolve them keeping upstream's code and re-applying the fork's small
"agentic:" hooks, then:
  git add <files> && git commit --no-edit
  $0 --verify
EOF
  exit 1
fi

finish "$sync_branch"
