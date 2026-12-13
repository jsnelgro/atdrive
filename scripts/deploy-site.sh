#!/usr/bin/env bash
# Deploys atdrive.app, the product page (site/; docs/CLOUDFLARE.md), to Cloudflare. The web client
# is scripts/deploy-web.sh.
#
#   scripts/deploy-site.sh preview <name>
#       Deploys site/public as the Preview <name> (pr-123): its own URL,
#       <name>-atdrive-site.<subdomain>.workers.dev. Prints that URL last.
#   scripts/deploy-site.sh delete <name>
#       Deletes the Preview <name>.
#   scripts/deploy-site.sh production
#       Deploys site/public to atdrive.app (and atdrive-site.<subdomain>.workers.dev).
#   scripts/deploy-site.sh check <url>
#       Checks a deployment answers with the page.
#
# All but check need CLOUDFLARE_API_TOKEN and CLOUDFLARE_ACCOUNT_ID, and Node 22. There's no
# build: the files in site/public are the site.
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD

# The same wrangler as scripts/deploy-web.sh.
wrangler_version=4.172.1

fail() { echo "error: $*" >&2; exit 1; }
usage() { sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

wrangler() { (cd "$root/site" && npx --yes "wrangler@$wrangler_version" "$@"); }

check_name() {
  [[ "${1:-}" =~ ^[a-z][a-z0-9-]{0,40}$ ]] ||
    fail "a Preview's name is lowercase letters, digits and dashes, starting with a letter (not '${1:-}')"
}

case "${1:-}" in
  preview)
    check_name "${2:-}"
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
    curl -fsS "$url/" | grep -q '<h1>ATDrive</h1>' || fail "$url/ isn't the product page"
    curl -fsS -o /dev/null "$url/style.css" || fail "$url/style.css failed"
    echo "$url answers with the product page."
    ;;
  *) usage ;;
esac
