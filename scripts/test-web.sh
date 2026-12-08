#!/usr/bin/env bash
# The web client's checks (web/): codegen, types, formatting, unit tests and the build.
# `--e2e` also runs it end to end against the reference PDS in Chrome (web/e2e, a heavier install).
set -euo pipefail
cd "$(dirname "$0")/../web"

npm ci --no-audit --no-fund
npm run gen
npx elm-format src/elm tests --validate > /dev/null
npx tsc --noEmit
npm run test:ts
npm run test:elm
npm run build

if [[ "${1:-}" == "--e2e" ]]; then
  (cd e2e && npm ci --no-audit --no-fund)
  npm run e2e
fi
