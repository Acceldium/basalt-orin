#!/usr/bin/env bash
# Pull upstream into this ported branch and tell you what it cost.
#
#   ./tools/jetson/sync-upstream.sh              fetch, report ahead/behind, stop there
#   ./tools/jetson/sync-upstream.sh --merge      the above, then merge upstream into this branch
#   ./tools/jetson/sync-upstream.sh --rebase     same, but rebase this branch's own commits on top
#   ./tools/jetson/sync-upstream.sh --diff       the patches upstream has that this branch lacks
#
# Nothing here pushes, force-pushes, or deletes. A conflicted merge is left for you to resolve, or
# undone with --abort on the relevant git command; the script says which.
#
# Overridable: UPSTREAM_REMOTE (default: a remote named `upstream`, else the remote whose URL matches
# UPSTREAM_URL_PATTERN=Basalt-Ampere that this branch does not push to, else `origin`),
# UPSTREAM_BRANCH (default: that remote's default branch, else `ampere-sm86`).
set -euo pipefail

UPSTREAM_URL_PATTERN=${UPSTREAM_URL_PATTERN:-Basalt-Ampere}
UPSTREAM_BRANCH=${UPSTREAM_BRANCH:-}
MODE=check

case ${1:-} in
  --merge)  MODE=merge ;;
  --rebase) MODE=rebase ;;
  --diff)   MODE=diff ;;
  --check|"") MODE=check ;;
  -h|--help) sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) echo "unknown argument: $1 (try --help)" >&2; exit 2 ;;
esac

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)
root=$(cd -- "$here/../.." >/dev/null 2>&1 && pwd)
cd "$root"

git rev-parse --git-dir >/dev/null 2>&1 || { echo "not a git checkout: $root" >&2; exit 1; }

# Which remote is upstream? On a GitHub fork the fork itself is usually `origin` and the parent is
# `upstream`, so an explicit `upstream` wins; otherwise take the remote whose URL is the upstream
# project, skipping the one this branch pushes to. UPSTREAM_REMOTE overrides all of it, and the
# choice is printed so a wrong guess is visible rather than silent.
branch=$(git symbolic-ref --quiet --short HEAD || true)
[[ -n $branch ]] || { echo "detached HEAD: check out the ported branch first" >&2; exit 1; }

if [[ -z ${UPSTREAM_REMOTE:-} ]]; then
  # The push target comes from branch config, not @{push}, which wants a newer git than 2.34.
  tracked=$(git config --get "branch.$branch.pushRemote" || true)
  [[ -n $tracked ]] || tracked=$(git config --get remote.pushDefault || true)
  [[ -n $tracked ]] || tracked=$(git config --get "branch.$branch.remote" || true)
  if git remote get-url upstream >/dev/null 2>&1; then
    UPSTREAM_REMOTE=upstream
  else
    UPSTREAM_REMOTE=$(git remote -v | awk -v pat="$UPSTREAM_URL_PATTERN" -v skip="${tracked:-none}" \
      '$3 == "(fetch)" && $2 ~ pat && $1 != skip {print $1; exit}') || true
    [[ -n $UPSTREAM_REMOTE ]] || UPSTREAM_REMOTE=origin
  fi
fi

echo "upstream  $UPSTREAM_REMOTE ($(git remote get-url "$UPSTREAM_REMOTE"))"
echo "branch    $branch"

if [[ -z $UPSTREAM_BRANCH ]]; then
  UPSTREAM_BRANCH=$(git -c credential.helper= ls-remote --symref "$UPSTREAM_REMOTE" HEAD 2>/dev/null \
    | awk '/^ref:/ {sub("refs/heads/", "", $2); print $2; exit}') || true
  [[ -n $UPSTREAM_BRANCH ]] || UPSTREAM_BRANCH=ampere-sm86
fi

# A dirty tree makes a merge impossible to reason about, so refuse before touching anything.
if [[ -n $(git status --porcelain --untracked-files=no) ]]; then
  echo "working tree has uncommitted changes; commit or stash them first" >&2
  git status --short --untracked-files=no >&2
  exit 1
fi

git -c credential.helper= fetch --quiet --tags "$UPSTREAM_REMOTE" "$UPSTREAM_BRANCH"
remote_ref=$UPSTREAM_REMOTE/$UPSTREAM_BRANCH
# A mirror or a renamed default branch can leave the resolved name pointing at nothing; say which
# name was wrong instead of reporting "0 ahead, 0 behind" against a stale tracking ref.
if ! git rev-parse --verify --quiet "$remote_ref" >/dev/null; then
  echo "no such branch on the upstream remote: $remote_ref" >&2
  echo "branches there: $(git -c credential.helper= ls-remote --heads "$UPSTREAM_REMOTE" | awk -F/ '{printf "%s ", $3}')" >&2
  echo "re-run with UPSTREAM_BRANCH=<name>" >&2
  exit 1
fi

read -r behind ahead <<<"$(git rev-list --left-right --count "$remote_ref...$branch")"
echo "this branch is $ahead commit(s) ahead of, and $behind behind, $remote_ref"
if (( behind == 0 )); then
  echo "nothing upstream to take - the port already has every upstream commit"
  exit 0
fi

echo "upstream commits this branch lacks:"
git --no-pager log --oneline --no-decorate -n 20 "$branch..$remote_ref"
if (( behind > 20 )); then echo "  ... and $(( behind - 20 )) more"; fi

if [[ $MODE == diff ]]; then
  echo
  echo "files upstream changed that this branch lacks:"
  git --no-pager diff --stat "$branch...$remote_ref" | tail -30
  exit 0
fi
if [[ $MODE == check ]]; then
  echo
  echo "re-run with --merge or --rebase to take them"
  exit 0
fi

echo
conflict_state() {  # is the tree actually mid-conflict, or did the command just fail?
  git rev-parse -q --verify MERGE_HEAD >/dev/null 2>&1 && return 0
  git rev-parse -q --verify REBASE_HEAD >/dev/null 2>&1 && return 0
  git status --porcelain 2>/dev/null | grep -qE '^(UU|AA|DD|AU|UA|DU|UD) ' && return 0
  return 1
}

if [[ $MODE == rebase ]]; then
  if git rebase "$remote_ref"; then
    echo "took $behind upstream commit(s) into $branch (rebased)."
  elif conflict_state; then
    echo "rebase stopped on a conflict - the six ported files are the likely spots. Then either:" >&2
    echo "    <edit, git add, git rebase --continue>"
    echo "    git rebase --abort   # back to where it was" >&2
    exit 1
  else
    echo "rebase did not run (git's message above says why); the branch is unchanged" >&2
    exit 1
  fi
else
  if git merge --no-edit "$remote_ref"; then
    echo "took $behind upstream commit(s) into $branch."
  elif conflict_state; then
    echo "merge conflicts - the six ported files are the likely spots (see ORIN-PORT.md, 'What the port needed')."
    echo "Then either:" >&2
    echo "    <edit, git add, git commit>   # keep both sides where the gates allow it"
    echo "    git merge --abort   # back to where it was" >&2
    exit 1
  else
    echo "merge did not run (git's message above says why); the branch is unchanged" >&2
    exit 1
  fi
fi

echo "next: cmake --build build-orin -j 10   (full ctest line in ORIN-PORT.md), then:"
echo "    git push <your remote> $branch"
echo
echo "Watch for a port regression: upstream edits to the six gated files, or a raised"
echo "CUDA/driver floor in cmake/requirements.cmake or data/min-driver.txt, can break the sm_87 build."
