#!/usr/bin/env bash
# ATDrive's lexicons (lexicons/) on the network: each one a com.atproto.lexicon.schema record,
# keyed by its NSID, in the repo of the account the DNS record _lexicon.atdrive.app names
# (docs/LEXICONS.md). PDSes look them up there, e.g. for the sign-in consent screen.
#
#   scripts/lexicons.sh lint
#       Checks the schemas' syntax and style. No network.
#   scripts/lexicons.sh breaking
#       Checks that the changes since what's published keep to Lexicon's evolution rules (new
#       optional fields, no renames or new requirements). Nothing published yet passes.
#   scripts/lexicons.sh check
#       Checks that what's published is exactly lexicons/, that the DNS record resolves, and
#       nothing published is missing here. Fails if not.
#   scripts/lexicons.sh publish [--allow-breaking]
#       Publishes new and changed schemas, after lint and breaking, then checks. Needs the DNS
#       record in place, ATDRIVE_LEXICON_HANDLE (the account it names) and
#       ATDRIVE_LEXICON_APP_PASSWORD (an app password for it).
#   scripts/lexicons.sh dns
#       Whether the DNS record resolves, and if not, what to add.
#
# Uses goat, Bluesky's atproto command-line tool, at the version below: from the PATH if it's
# that version, else installed with Go into build/tools. Nothing here needs a credential but
# publish.
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD

# 0.3.0-beta is the first that reads space declarations (drive.json, inbox.json).
goat_version=v0.3.0-beta

fail() { echo "error: $*" >&2; exit 1; }
usage() { sed -n '2,23p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

goat_bin() {
  if command -v goat > /dev/null && [[ "$(goat --version 2>/dev/null)" == "goat version $goat_version" ]]; then
    command -v goat
    return
  fi
  local dir="$root/build/tools/goat-$goat_version"
  if [[ ! -x "$dir/goat" ]]; then
    command -v go > /dev/null || fail "needs goat $goat_version, or Go to install it (https://go.dev/dl/)"
    echo "Installing goat $goat_version into ${dir#"$root"/}" >&2
    GOBIN="$dir" go install "github.com/bluesky-social/goat@$goat_version" >&2
  fi
  echo "$dir/goat"
}

run_goat() { "$(goat_bin)" "$@"; }

# settings.json's `id` field is the drive's ID: renaming it would change the format.
lint() { run_goat lex lint --ignore-lint field-name-syntax; }

breaking() { run_goat lex breaking; }

# goat lex status lists every NSID: 🟢 in sync, 🟣 differs, 🟠 not published, ⭕ published but
# not here. It warns, and lists nothing as published, when the DNS record doesn't resolve.
check() {
  local out
  out=$(run_goat lex status 2>&1) || { echo "$out" >&2; fail "couldn't read what's published"; }
  echo "$out"
  if grep -q "did not resolve" <<< "$out"; then
    fail "_lexicon.atdrive.app doesn't resolve: add the DNS record (scripts/lexicons.sh dns)"
  fi
  if grep -q "⭕" <<< "$out"; then
    fail "published but not in lexicons/ (⭕): put it back, or take it down with goat lex unpublish <nsid>"
  fi
  if grep -q -e "🟣" -e "🟠" <<< "$out"; then
    fail "lexicons/ isn't published as it is (🟣 differs, 🟠 not published): scripts/lexicons.sh publish"
  fi
  echo "Published: lexicons/ is in sync."
}

case "${1:-}" in
  lint) lint ;;
  breaking) breaking ;;
  check) check ;;
  dns) run_goat lex check-dns ;;
  publish)
    allow_breaking=false
    case "${2:-}" in
      "") ;;
      --allow-breaking) allow_breaking=true ;;
      *) usage ;;
    esac
    [[ -n "${ATDRIVE_LEXICON_HANDLE:-}" ]] || fail "set ATDRIVE_LEXICON_HANDLE: the account _lexicon.atdrive.app names"
    [[ -n "${ATDRIVE_LEXICON_APP_PASSWORD:-}" ]] || fail "set ATDRIVE_LEXICON_APP_PASSWORD: an app password for it"
    lint
    if ! breaking; then
      $allow_breaking || fail "these changes break published schemas (above). If that's meant, --allow-breaking"
      echo "Publishing breaking changes (--allow-breaking)." >&2
    fi
    # goat publishes only to the account the DNS record names, and skips what's unchanged.
    # --update replaces what changed.
    GOAT_USERNAME="$ATDRIVE_LEXICON_HANDLE" GOAT_PASSWORD="$ATDRIVE_LEXICON_APP_PASSWORD" \
      run_goat lex publish --update
    check
    ;;
  *) usage ;;
esac
