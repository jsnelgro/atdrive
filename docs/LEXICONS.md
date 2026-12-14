# Publishing ATDrive's lexicons

ATDrive's record and space types (`lexicons/`, all `app.atdrive.*`) are published on the network
so that anyone can look them up. A PDS does this when an OAuth scope names a space type: it shows
the type's `title` on the consent screen, and refuses the sign-in if it can't find it. So ATDrive
can name its own space types in its scope (`OAuthLogin.lexiconsPublished`, PLAN.md's *Protocol
notes*) instead of asking for every space (`space:*`).

## What it changes on the consent screen

Before they were published, ATDrive's scope named spaces of any type under any authority (`space:*?authority=*`: other
people's drives it reads, and inboxes it writes invites to). The PDS rates that as every space on
the network: a red warning, "Every space and all of your personal data", which has to be
acknowledged. Naming ATDrive's own space types instead (`app.atdrive.drive`, `app.atdrive.inbox`)
drops that to a yellow note ("Spaces can hold personal data") on rows titled with the types'
`title` ("ATDrive"). The PDS only accepts a named space type it can look up, so this needs the
lexicons published: `repo:` scopes don't help, since ATDrive's data is in spaces, not the public
repo. (A permission set, `include:app.atdrive.…`, a lexicon of its own, would show without even
the note. Later.)

## How they're found

1. An NSID's authority is its domain, reversed, without the last part: `app.atdrive.drive` →
   `atdrive.app`. All of ATDrive's NSIDs share that one.
2. A DNS TXT record at `_lexicon.atdrive.app` names an account: `did=did:plc:…`.
3. That account's repo has each schema as a `com.atproto.lexicon.schema` record, keyed by its NSID
   (`at://did:plc:…/com.atproto.lexicon.schema/app.atdrive.drive`): the JSON file as it is, plus
   `$type`.

See atproto's [Lexicon lifecycle](https://atproto.com/guides/publishing-lexicons) guide.

## Publishing them the first time

Two steps, with any account you already have (yours is fine) and no app password:

1. **Publish** with the `atdrive` command-line tool, signing in as that account in the browser
   (it asks only to write schema records):

   ```bash
   atdrive dev lexicons publish <handle>
   ```

   It prints the DNS record to add.
2. **Add the DNS record** in the `atdrive.app` zone (on Cloudflare: DNS → Records → Add record):

   | Type | Name | Content |
   |---|---|---|
   | TXT | `_lexicon` | `did=did:plc:…` (the account's DID, as printed) |

   `scripts/lexicons.sh check` then says whether they resolve (anyone can run it: it needs no
   credentials).

**Then the sign-in scope names ATDrive's space types** (`OAuthLogin.lexiconsPublished`, and the
web client's scope in `web/src/ts/oauthMetadata.ts`, which asks for every space only when the
Spaces folder is switched on). That's what makes sign-in depend on the lexicons being found (see
*The domain*).

**Which account:** one with a `did:plc` DID (any account made on a PDS has one, e.g. on
bsky.social), on any PDS, with any handle: the DNS record names its DID, so moving it to another
PDS or changing its handle changes nothing here. Not a `did:web`, which would tie it to a domain.
To move the schemas to another account later (say, one that does nothing else), publish from it
and change the record.

## Publishing changes from CI (optional)

`atdrive dev lexicons publish` writes every schema each time. To have changes published on their
own as they merge:

1. The DNS record has to name the account first: goat, which CI uses, only publishes to it.
2. Make an app password for the account (on its PDS's settings; on Bluesky, Settings → Privacy
   and security → App passwords). In GitHub, Settings → Environments → New environment
   `lexicons`, with two secrets: `LEXICON_HANDLE` (the account's handle or DID) and
   `LEXICON_APP_PASSWORD`. Limiting the environment to `main` (Deployment branches) keeps pull
   requests away from it.
3. Actions → Lexicons → Run workflow, or on your own machine (needs Go):

   ```bash
   ATDRIVE_LEXICON_HANDLE=<handle> ATDRIVE_LEXICON_APP_PASSWORD=<app password> scripts/lexicons.sh publish
   ```

## Keeping them in sync

`scripts/lexicons.sh` does it with [goat](https://github.com/bluesky-social/goat) (pinned there,
installed with Go if it isn't on the PATH), and `.github/workflows/lexicons.yml` runs it:

- **Pull requests** that change `lexicons/` are linted, and compared with what's published for
  breaking changes.
- **Each merge to `main`** that changes them publishes what's new or changed, then checks that
  what's published matches `lexicons/` (once it has the secrets, above; it skips without them).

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
- **Now that the scope is narrowed:** every sign-in, from the CLI, the Mac app,
  my.atdrive.app and self-hosted copies of the web client alike, needs the PDS to resolve
  `app.atdrive.drive`: the DNS record, and the publishing account's PDS, have to answer. The
  reference PDS fetches lexicons with no cache of its own yet (`packages/pds/src/context.ts`).
- **What keeps it loose:** the record points to a DID, not a host, so the account can move PDS or
  handle freely; nothing is served from the website; and moving the schemas to another account is
  one TXT record and one `publish`.
