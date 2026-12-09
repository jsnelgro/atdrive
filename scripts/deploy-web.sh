#!/usr/bin/env bash
# Deploys the web client to Cloudflare (docs/CLOUDFLARE.md; the Worker is web/wrangler.toml).
#
#   scripts/deploy-web.sh build [--source <dir>] [--origin https://<host>]
#       Builds the site into web/.deploy/site. Needs no Cloudflare credentials.
#   scripts/deploy-web.sh preview <name>
#       Deploys web/.deploy/site as the Preview <name> (pr-123, main): its own URL,
#       <name>-atdrive-web.<subdomain>.workers.dev, which stays the same as it's updated.
#       Prints that URL last.
#   scripts/deploy-web.sh delete <name>
#       Deletes the Preview <name>.
#   scripts/deploy-web.sh production
#       Deploys web/.deploy/site to my.atdrive.app (and atdrive-web.<subdomain>.workers.dev).
#   scripts/deploy-web.sh check <url>
#       Checks a deployment answers: the page, a route, and client-metadata.json for its host.
#
# `build` builds the web client of <dir> (a checkout; this repository by default), so a pull
# request's code can be built with this checkout's deploy files, and without the credentials the
# deploy needs. It builds the way a release is built when <dir> has scripts/build-web-release.sh:
# that, then the archive's configure.sh, which checks every file against release.json and prints
# the fingerprint, for --origin (https://my.atdrive.app by default). Before that script, it runs
# `npm run build`. Either way, the site keeps client-metadata.template.json and not
# client-metadata.json: the Worker writes that for whichever host it's asked on, so the same
# files sign in on every Preview's URL.
#
# The others need CLOUDFLARE_API_TOKEN and CLOUDFLARE_ACCOUNT_ID, and Node 22.
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD

wrangler_version=4.172.1
# The host a template is written for (`placeholderOrigin` in web/vite/hosting.ts).
placeholder=https://atdrive-host.invalid
site="$root/web/.deploy/site"

fail() { echo "error: $*" >&2; exit 1; }
usage() { sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

wrangler() { (cd "$root/web" && npx --yes "wrangler@$wrangler_version" "$@"); }

check_name() {
  [[ "${1:-}" =~ ^[a-z][a-z0-9-]{0,40}$ ]] ||
    fail "a Preview's name is lowercase letters, digits and dashes, starting with a letter (not '${1:-}')"
}

need_site() {
  [[ -f "$site/index.html" && -f "$site/client-metadata.template.json" ]] ||
    fail "nothing built in web/.deploy/site: run scripts/deploy-web.sh build first"
}

build() {
  local source=$root origin=https://my.atdrive.app
  while (($#)); do
    case "$1" in
      --source) source=$(cd "${2:?}" && pwd); shift 2 ;;
      --origin) origin=${2:?}; shift 2 ;;
      *) usage ;;
    esac
  done
  rm -rf "$site"
  mkdir -p "$(dirname "$site")"

  if [[ -x "$source/scripts/build-web-release.sh" ]]; then
    # As released: the archive, checked by its own configure.sh.
    "$source/scripts/build-web-release.sh"
    local version stage
    version=$("$source/scripts/version.sh")
    stage=$(mktemp -d)
    tar -xzf "$source/dist/atdrive-web-$version.tar.gz" -C "$stage"
    "$stage/atdrive-web-$version/configure.sh" "$origin"
    mv "$stage/atdrive-web-$version/site" "$site"
    rm -rf "$stage"
    # The Worker writes client-metadata.json for whichever host it's asked on (worker.ts).
    rm "$site/client-metadata.json"
  else
    # Before releases (#105): a plain build, with the metadata written for the placeholder host.
    (cd "$source/web" && npm ci --no-audit --no-fund && rm -rf dist &&
      ATDRIVE_WEB_ORIGIN=$placeholder npm run build)
    cp -R "$source/web/dist" "$site"
    mv "$site/client-metadata.json" "$site/client-metadata.template.json"
  fi
  grep -q "$placeholder" "$site/client-metadata.template.json" ||
    fail "client-metadata.template.json doesn't name $placeholder"
  echo "Built web/.deploy/site from $source."
}

case "${1:-}" in
  build) shift; build "$@" ;;
  preview)
    check_name "${2:-}"
    need_site
    out=$(mktemp)
    # With --json, wrangler writes its errors to stdout too: show them if it fails.
    if ! wrangler preview --name "$2" --json > "$out"; then
      cat "$out" >&2
      fail "wrangler preview failed"
    fi
    # `--json` prints {"preview": {..., "urls": [...]}, "deployment": {...}}.
    url=$(node -e '
      const text = require("fs").readFileSync(process.argv[1], "utf8")
      const { preview } = JSON.parse(text.slice(text.indexOf("{")))
      const url = (preview.urls ?? []).find((u) => u.includes(".workers.dev")) ?? preview.urls?.[0]
      if (!url) { console.error(text); process.exit(1) }
      console.log(url.startsWith("https://") ? url : `https://${url}`)
    ' "$out")
    rm "$out"
    echo "$url"
    ;;
  delete)
    check_name "${2:-}"
    wrangler preview delete --name "$2" --skip-confirmation
    ;;
  production)
    need_site
    wrangler deploy
    ;;
  check)
    url=${2%/}
    [[ "$url" =~ ^https://[a-z0-9.-]+$ ]] || fail "check takes https://<host>"
    # A new hostname can take a few seconds to answer everywhere.
    for attempt in 1 2 3 4 5 6; do
      curl -fsS -o /dev/null "$url/" 2>/dev/null && break
      ((attempt < 6)) || fail "$url/ doesn't answer"
      sleep 10
    done
    for path in / /open /oauth/callback; do
      type=$(curl -fsS -o /dev/null -w '%{content_type}' "$url$path") || fail "$url$path failed"
      [[ "$type" == text/html* ]] || fail "$url$path is $type, not the page"
    done
    curl -fsS "$url/client-metadata.json" | node -e '
      const want = process.argv[1] + "/client-metadata.json"
      const { client_id } = JSON.parse(require("fs").readFileSync(0, "utf8"))
      if (client_id !== want) { console.error(`client_id is ${client_id}, not ${want}`); process.exit(1) }
    ' "$url" || fail "$url/client-metadata.json doesn't name $url"
    echo "$url answers, and signs in as $url/client-metadata.json."
    ;;
  *) usage ;;
esac
