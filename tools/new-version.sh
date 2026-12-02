#!/usr/bin/env bash
# Create (or update) the version branch for a RackWare download link and push it.
# GitHub then builds rackware-rmm-gcp-poc-<version>.zip in the release rmm-<version>.
#   bash tools/new-version.sh 'ftp://user:pass@ftp.rackwareinc.com/my_releases/rackware-v7.7.6.5-x86_64.sh'
# The version is taken from the file name (rackware-v<version>-x86_64.sh).
set -euo pipefail
cd "$(dirname "$0")/.."
url="${1:?Usage: bash tools/new-version.sh '<RackWare download link>'}"
file="$(basename "${url%%\?*}")"
ver="$(sed -nE 's/^rackware-v?([0-9]+(\.[0-9]+)+).*\.sh$/\1/p' <<<"$file")"
[ -n "$ver" ] || { echo "Cannot read the version from '$file' (expected rackware-v<version>-x86_64.sh)"; exit 1; }
git diff --quiet && git diff --cached --quiet || { echo "Commit or stash your changes first."; exit 1; }
start="$(git rev-parse --abbrev-ref HEAD)"
git fetch -q origin
if git show-ref -q "refs/remotes/origin/$ver"; then
  git checkout -q -B "$ver" "origin/$ver"
  git merge -q --no-edit origin/main
else
  git checkout -q -B "$ver" origin/main
fi
cat > release.auto.tfvars <<EOF
# RackWare release of this package (branch $ver). Built into rackware-rmm-gcp-poc-$ver.zip.
installer_version = "$ver"
installer_url     = "$url"
EOF
git add release.auto.tfvars
git diff --cached --quiet || git commit -q -m "RackWare $ver download link"
git push -q -u origin "$ver"
git checkout -q "$start"
echo "Branch $ver pushed. Zip: release rmm-$ver (built by GitHub in about a minute)."
