# my.atdrive.app on Cloudflare

ATDrive's web client is hosted on Cloudflare Workers, as static assets: the release's files as
they are, with its `_headers` (the CSP and caching) and every unknown path serving `index.html`.
Each pull request gets a **Preview** with its own URL, for trying it on a phone.
(Hosting it anywhere else: [SELF-HOSTING.md](SELF-HOSTING.md).)

| What | Where | When |
|---|---|---|
| Production | `https://my.atdrive.app` (and `atdrive-web.<subdomain>.workers.dev`) | each merge to `main` that touches the web client, or by hand |
| A pull request | `https://pr-<number>-atdrive-web.<subdomain>.workers.dev` | each push; deleted when it closes |

`<subdomain>` is the account's workers.dev subdomain. A pull request's URL is posted as a
comment on it.

**my.atdrive.app follows `main`, not the version.** Version tags are releases for the desktop
apps, the CLI and self-hosting (`atdrive-web-<version>.tar.gz`); the hosted page doesn't wait for
one. Its footer says which commit it was built from. Each build of `main` is a new release as far
as the browser is concerned (its `release.json` names the commit, so the fingerprint changes), so
people with the page open are offered it like any update: "An update to ATDrive is
available", built from a1b2c3d, with a link to the commits since theirs (the version shows only
when it changed). Built from a tag's commit, it's that release
byte for byte, with the published fingerprint. Only merges that change what the web client is
built from deploy (`web/`, `lexicons/`, the web scripts, the version), so an unrelated merge
doesn't offer an empty update. To put an older build back, run **Web deploy** on its tag or
branch.

## The files

- `web/wrangler.toml`: the Worker, `atdrive-web`.
- `web/hosting/cloudflare/worker.ts`: runs only for `/client-metadata.json` (below) and
  `/.well-known/apple-app-site-association` (served as JSON); everything else is the files.
- `scripts/deploy-web.sh`: `build` (no credentials), then `preview <name>`, `delete <name>` or
  `production`, and `check <url>` (the page answers, and `client-metadata.json` names its host). It builds the way a release is built (`scripts/build-web-release.sh`, then the
  archive's `configure.sh`, which checks every file against `release.json` and prints the
  fingerprint), so my.atdrive.app serves exactly what a release built from the same commit would.
- `.github/workflows/web-preview.yml` (pull requests) and `web-deploy.yml` (`main`, and **Run
  workflow** for any branch or tag).

## Signing in on every URL

The OAuth client ID is the URL of `client-metadata.json`, which has to name the host it's on, so
a file written for my.atdrive.app can't sign anyone in on a Preview. So the deployed site keeps
the release's `client-metadata.template.json`, and the Worker writes `client-metadata.json` from
it for whichever host it's asked on, as `configure.sh` does for one host. Cloudflare sends the
Worker only its own hosts, so it can't be made to name another. Signing in works the same on
my.atdrive.app, workers.dev and every Preview.

Each URL is its own origin: its own sign-in, its own installed release, its own offline data.
A Preview updated by a push offers the update like any release ("An update to ATDrive is available");
**Update** takes it. The PDS's consent page names the Preview's host, not my.atdrive.app.

## Setting it up (once, from a phone)

1. **Cloudflare API token.** In the Cloudflare dashboard: profile icon → **My Profile** → **API
   Tokens** → **Create Token** → the **Edit Cloudflare Workers** template. Under *Account
   Resources* pick your account; under *Zone Resources*, the atdrive.app zone (or *All zones*).
   **Continue to summary** → **Create Token**, and copy it.
2. **Account ID.** Dashboard → **Workers & Pages**: *Account ID* is on the right (or it's the
   long hex string in the dashboard's address, `dash.cloudflare.com/<account ID>/…`). If the page
   asks you to choose a **workers.dev subdomain**, choose one: Previews live under it.
3. **GitHub secrets.** In a browser (the GitHub app can't): the repository → **Settings** →
   **Secrets and variables** → **Actions** → **New repository secret**, twice:
   `CLOUDFLARE_API_TOKEN` and `CLOUDFLARE_ACCOUNT_ID`.
4. **my.atdrive.app** (production only; Previews don't need it). atdrive.app has to be a zone in
   the same Cloudflare account: **Add a domain** → atdrive.app → the Free plan, then at the
   registrar, change its nameservers to the two Cloudflare names. Nothing else: the production
   deploy adds the `my` record and its certificate (it fails until the zone is active).

Then every push to a pull request deploys its Preview. For a pull request stacked on another
(its base isn't `main`), one with merge conflicts (GitHub doesn't run its workflows), or one that
hasn't been pushed since this was set up, comment `/preview` on it. To deploy production now: **Actions** → **Web deploy** → **Run workflow**.

## atdrive.app, the product page

A second Worker, `atdrive-site`, serves the product page at the zone's apex: the files in
`site/public` as they are (one page, no script, its CSP in `_headers`), with no build.

- `site/wrangler.toml`: the Worker, with the custom domain `atdrive.app`.
- `scripts/deploy-site.sh`: `preview <name>`, `delete <name>`, `production`, `check <url>`.
- `.github/workflows/site-deploy.yml`: production on each push to `main` that changes the site
  (or **Actions** → **Site deploy** → **Run workflow**), and a Preview
  (`pr-<number>-atdrive-site.<subdomain>.workers.dev`) of each pull request that changes it.

It uses the same secrets and zone as the web client. If atdrive.app already has a DNS record at
its apex (an `A`, `AAAA` or `CNAME` for `atdrive.app` itself), delete it first: Cloudflare won't
put a custom domain over one.

## Notes

- **No COOP/COEP needed.** The offline database is SQLite's `opfs-sahpool` VFS, which works
  without cross-origin isolation (no `SharedArrayBuffer`). `_headers` sends
  `Cross-Origin-Opener-Policy: same-origin`, and no `Cross-Origin-Embedder-Policy`.
- **Previews are public**, like the site. workers.dev Previews carry `X-Robots-Tag: noindex`.
  Cloudflare Access can put a sign-in in front of them if that's ever wanted.
- **Limits** (Free plan): 100 Previews per Worker, the oldest deleted first. A Preview made with
  `/preview` for a pull request whose base isn't `main` isn't deleted when it closes (its base
  has no workflow to do it): the limit clears it eventually, or `scripts/deploy-web.sh delete pr-<n>`.
- Pull requests from forks get no Preview by themselves (no secrets); a collaborator's `/preview`
  comment deploys one. The pull request's code is built in a job without the token; only the
  built files reach the job that uploads them.
- Without the secrets, the workflows skip with a note rather than fail.
- Wrangler's version is pinned in `scripts/deploy-web.sh`. Previews (`wrangler preview`) need
  4.135 or later.
