#!/usr/bin/env bash
# Gets a release of ATDrive's web client ready for your host (docs/SELF-HOSTING.md):
#
#   ./configure.sh https://drive.example.com
#
# 1. Checks every file in site/ against site/release.json, and prints the release's fingerprint
#    (the SHA-256 of release.json) to compare with the published one.
# 2. Writes site/client-metadata.json, the OAuth client's metadata for that host, from
#    site/client-metadata.template.json. Its URL is the client ID people sign in with, so it
#    must name the host exactly as people reach it.
#
# Then upload everything in site/. Run it again for another host: nothing else changes.
set -euo pipefail

fail() { echo "error: $*" >&2; exit 1; }

origin="${1:-}"
site="${2:-$(cd "$(dirname "$0")" && pwd)/site}"
[[ -n "$origin" ]] || fail "usage: ./configure.sh https://<host> [site folder]"
origin="${origin%/}"
[[ "$origin" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?$ ]] ||
  fail "give the host as https://<host>, with no path: the web client has to be the root of its own origin (not $origin)."
[[ -f "$site/release.json" && -f "$site/client-metadata.template.json" ]] || fail "no release in $site"

if command -v sha256sum >/dev/null; then sha256() { sha256sum "$1" | cut -d' ' -f1; }
elif command -v shasum >/dev/null; then sha256() { shasum -a 256 "$1" | cut -d' ' -f1; }
else fail "needs sha256sum or shasum"; fi

# release.json has one file per line: "/path": "<sha256>"
count=0
while IFS= read -r line; do
  [[ "$line" =~ ^\ *\"(/[^\"]+)\":\ \"([0-9a-f]{64})\" ]] || continue
  path="${BASH_REMATCH[1]}" want="${BASH_REMATCH[2]}"
  [[ "$path" != *..* ]] || fail "release.json lists $path"
  [[ -f "$site$path" ]] || fail "$path is missing from $site"
  [[ "$(sha256 "$site$path")" == "$want" ]] || fail "$path doesn't match release.json: this isn't the release it says it is."
  count=$((count + 1))
done < "$site/release.json"
((count > 0)) || fail "release.json lists no files"

sed "s|https://atdrive-host.invalid|$origin|g" "$site/client-metadata.template.json" > "$site/client-metadata.json"

version=$(sed -n -E 's/^ *"version": "([^"]+)".*/\1/p' "$site/release.json")
echo "ATDrive $version: all $count files match release.json."
echo "Release fingerprint: $(sha256 "$site/release.json")"
echo "Wrote client-metadata.json for $origin. Upload everything in $site."
