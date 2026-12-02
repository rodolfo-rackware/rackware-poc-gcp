#!/usr/bin/env bash
# Merge main into every version branch and push, so each version zip gets the latest wizard/scripts.
# Run after pushing a change to main:  bash tools/sync-versions.sh
set -euo pipefail
cd "$(dirname "$0")/.."
git diff --quiet && git diff --cached --quiet || { echo "Commit or stash your changes first."; exit 1; }
start="$(git rev-parse --abbrev-ref HEAD)"
git fetch -q origin
for ref in $(git for-each-ref --format='%(refname:short)' 'refs/remotes/origin/[0-9]*'); do
  b="${ref#origin/}"
  git checkout -q -B "$b" "$ref"
  if git merge-base --is-ancestor origin/main HEAD; then echo "$b: up to date"; continue; fi
  git merge -q --no-edit origin/main || { git merge --abort; echo "$b: CONFLICT - fix by hand"; git checkout -q "$start"; exit 1; }
  git push -q origin "$b"
  echo "$b: merged main and pushed (GitHub rebuilds rackware-rmm-gcp-poc-$b.zip)"
done
git checkout -q "$start"
