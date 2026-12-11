#!/usr/bin/env bash
# Builds the web client's release (docs/SELF-HOSTING.md), packed like the CLI's:
#   dist/atdrive-web-<version>.tar.gz               the site, configure.sh and a README
#   dist/atdrive-web-<version>.tar.gz.sha256
#   dist/atdrive-web-<version>.release.json         every file's SHA-256: what the release is
#   dist/atdrive-web-<version>.release.json.sha256  the release's fingerprint
#
# The build is reproducible: the same commit builds the same files on any machine with the same
# Node major version (22, as CI), so anyone can check a published release by running this at its
# tag and comparing release.json. It refuses a tree with changes to web/ (its commit would say
# `+`), and builds without any of the build-time settings (VITE_*, ATDRIVE_WEB_ORIGIN): a
# release is the same for every host; configure.sh adds what's per host.
#
# Needs Node 22 and npm, git, GNU tar (Linux; on a Mac, gtar) and gzip.
#
# Usage: scripts/build-web-release.sh [--allow-changes]
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD

fail() { echo "error: $*" >&2; exit 1; }

# The repository may belong to another user in a container (`docker run -v`): let git read it,
# for this script only.
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory GIT_CONFIG_VALUE_0="$root"

if [[ "${1:-}" != "--allow-changes" && -n "$(git status --porcelain -- web)" ]]; then
  fail "web/ has changes: a release is built from a commit (or pass --allow-changes to try one)."
fi
tar=tar
command -v gtar >/dev/null && tar=gtar
"$tar" --version 2>/dev/null | grep -q 'GNU tar' || fail "needs GNU tar (gtar on a Mac) for a reproducible archive."

version=$(scripts/version.sh)
name="atdrive-web-$version"
for var in $(env | sed -n -E 's/^(VITE_[A-Za-z0-9_]*|ATDRIVE_WEB_ORIGIN|ATDRIVE_APPLE_APP_ID)=.*/\1/p'); do unset "$var"; done
export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-$(git log -1 --format=%ct)}"

cd web
npm ci --no-audit --no-fund
rm -rf dist
npm run build
cd "$root"

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage/$name"
cp -R web/dist "$stage/$name/site"
cp web/hosting/configure.sh "$stage/$name/"
cp docs/SELF-HOSTING.md "$stage/$name/README.md"
chmod 755 "$stage/$name/configure.sh"

mkdir -p dist
"$tar" --sort=name --mtime="@$SOURCE_DATE_EPOCH" --owner=0 --group=0 --numeric-owner \
  --mode='u+rwX,go+rX,go-w' -C "$stage" -cf - "$name" | gzip -n -9 > "dist/$name.tar.gz"
cp web/dist/release.json "dist/$name.release.json"

cd dist
for file in "$name.tar.gz" "$name.release.json"; do
  if command -v sha256sum >/dev/null; then sha256sum "$file"; else shasum -a 256 "$file"; fi > "$file.sha256"
done
echo "dist/$name.tar.gz"
echo "release fingerprint: $(cut -d' ' -f1 "$name.release.json.sha256")"
