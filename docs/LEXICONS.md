# Publishing ATDrive's lexicons

ATDrive's record and space types (`lexicons/`, all `app.atdrive.*`) are published on the network
so that anyone can look them up. A PDS does this when an OAuth scope names a space type: it shows
the type's `title` on the consent screen, and refuses the sign-in if it can't find it. That's why
ATDrive asks for `space:*` (every space) until they're published (`OAuthLogin.lexiconsPublished`,
PLAN.md's *Protocol notes*).

## How they're found

1. An NSID's authority is its domain, reversed, without the last part: `app.atdrive.drive` →
   `atdrive.app`. All of ATDrive's NSIDs share that one.
2. A DNS TXT record at `_lexicon.atdrive.app` names an account: `did=did:plc:…`.
3. That account's repo has each schema as a `com.atproto.lexicon.schema` record, keyed by its NSID
   (`at://did:plc:…/com.atproto.lexicon.schema/app.atdrive.drive`): the JSON file as it is, plus
   `$type`.

See atproto's [Lexicon lifecycle](https://atproto.com/guides/publishing-lexicons) guide.

## Setting it up (once)

1. **The account that publishes.** Use one that does nothing else, with a `did:plc` DID (any
   account made on a PDS has one, e.g. on bsky.social). It can live on any PDS and have any
   handle: the DNS record names its DID, so moving it to another PDS or changing its handle
   changes nothing here. Don't use a `did:web`, which would tie it to a domain.
2. **The DNS record**, in the `atdrive.app` zone (on Cloudflare: DNS → Records → Add record):

   | Type | Name | Content |
   |---|---|---|
   | TXT | `_lexicon` | `did=did:plc:…` (the account's DID) |

   `scripts/lexicons.sh dns` says whether it resolves. It has to be there before publishing:
   goat only publishes to the account it names.
3. **An app password** for the account (on its PDS's settings; on Bluesky, Settings → Privacy and
   security → App passwords). Then in GitHub, Settings → Environments → New environment
   `lexicons`, with two secrets: `LEXICON_HANDLE` (the account's handle or DID) and
   `LEXICON_APP_PASSWORD`. Limiting the environment to `main` (Deployment branches) keeps pull
   requests away from it.
4. **Publish:** Actions → Lexicons → Run workflow. Or on your own machine (needs Go):

   ```bash
   ATDRIVE_LEXICON_HANDLE=<handle> ATDRIVE_LEXICON_APP_PASSWORD=<app password> scripts/lexicons.sh publish
   ```

5. **Check** with `scripts/lexicons.sh check` (anyone can: it needs no credentials).
6. **Then narrow the sign-in scope**, in a change of its own: set `OAuthLogin.lexiconsPublished`
   and the web client's scope (`web/src/ts/oauthMetadata.ts`), once a sign-in with the narrow
   scope works on the live PDS. That's the step that makes sign-in depend on the lexicons being
   found (see *The domain*).

## Keeping them in sync

`scripts/lexicons.sh` does it with [goat](https://github.com/bluesky-social/goat) (pinned there,
installed with Go if it isn't on the PATH), and `.github/workflows/lexicons.yml` runs it:

- **Pull requests** that change `lexicons/` are linted, and compared with what's published for
  breaking changes.
- **Each merge to `main`** that changes them publishes what's new or changed, then checks that
  what's published matches `lexicons/`.

Once published, a schema should only change in ways that old readers accept: new optional fields,
new types, new known values. Removing or renaming a field, making one required, or changing its
type breaks them, and `publish` refuses it unless given `--allow-breaking` (a new NSID is the
usual way instead). A schema taken out of `lexicons/` stays published until
`goat lex unpublish <nsid>` removes it; `check` fails until then.

## The domain

What ties ATDrive to `atdrive.app`, and what publishing adds:

- **Already:** the NSIDs. Every record and space ATDrive writes is typed `app.atdrive.*`, so the
  types can't move to another domain without a change to the format. Publishing doesn't change
  that.
- **With publishing:** whoever controls `atdrive.app`'s DNS decides which account's schemas
  `app.atdrive.*` resolves to. If the domain lapsed, someone else could publish other schemas
  under ATDrive's types, with their own title on the consent screen.
- **Once the scope is narrowed (step 6):** every sign-in, from the CLI, the Mac app,
  my.atdrive.app and self-hosted copies of the web client alike, needs the PDS to resolve
  `app.atdrive.drive`: the DNS record, and the publishing account's PDS, have to answer. The
  reference PDS fetches lexicons with no cache of its own yet (`packages/pds/src/context.ts`).
  Until then, nothing depends on it.
- **What keeps it loose:** the record points to a DID, not a host, so the account can move PDS or
  handle freely; nothing is served from the website; and moving the schemas to another account is
  one TXT record and one `publish`.
