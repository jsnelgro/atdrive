# Hosting ATDrive's web client

ATDrive's web client is a folder of static files. It has no server of its own: the page reads
drives straight from their owners' PDSes, in the browser. Any static host that serves HTTPS can
run it, under any domain, and every copy works the same. Nothing depends on `my.atdrive.app`: if
it's down, a copy on another host opens the same links and signs in to the same accounts.

The web client must be the whole of its origin: its own domain or subdomain
(`drive.example.com`), not a path inside another site (`example.com/atdrive/`).

## From a release

Each ATDrive release has the web client next to the CLI and the apps (on GitHub and on the
Tangled tag):

| File | What it is |
|---|---|
| `atdrive-web-<version>.tar.gz` | The site, `configure.sh`, and this guide |
| `atdrive-web-<version>.release.json` | Every file of the site and its SHA-256 |
| `….sha256` | The checksum of each. For `release.json`, that's the release's **fingerprint** |

1. Download the archive and check it: `sha256sum -c atdrive-web-<version>.tar.gz.sha256`
   (`shasum -a 256 -c` on a Mac).
2. Unpack it and name your host:

   ```sh
   tar -xzf atdrive-web-<version>.tar.gz
   cd atdrive-web-<version>
   ./configure.sh https://drive.example.com
   ```

   It checks every file in `site/` against `site/release.json`, prints the fingerprint (compare
   it with the published `.release.json.sha256`), and writes `site/client-metadata.json`: the
   OAuth client's metadata, whose URL is the client ID people sign in with. That's the only file
   that's different on each host.
3. Upload everything in `site/` to the root of the host.
4. Set the host up as below: unknown paths serve `index.html`, and the headers.

Don't change the other files. The page checks its files against `release.json` before it
installs them, and refuses a release that doesn't match. A changed release also wouldn't match
the published fingerprint, so people couldn't tell it from a tampered one.

## What the host has to do

- **Every path that isn't a file serves `/index.html`** with status 200: it's one page
  (`/open#…` for links, `/oauth/callback` for signing in, `/` for your drive).
- **`/client-metadata.json` as `application/json`**, at exactly that URL, without a redirect. The
  PDS fetches it when someone signs in.
- **`/sw.js` at the root**, as JavaScript, and not cached for long (`Cache-Control: no-cache`).
  It's the service worker, whose scope is the whole site.
- **Headers** (recommended). The page carries its Content Security Policy itself, in a `<meta>`,
  so it holds on any host. As headers, it can also forbid framing (`frame-ancestors`). `site/_headers`
  has them all, and the policy is in it to copy:
  - `Content-Security-Policy:` the line in `_headers`
  - `X-Content-Type-Options: nosniff`, `Referrer-Policy: no-referrer`,
    `Cross-Origin-Opener-Policy: same-origin`
  - `Cache-Control: public, max-age=31536000, immutable` on `/assets/*`. Their names carry their
    hash, so they never change.

### Cloudflare Workers

my.atdrive.app runs this way: Workers static assets serving the release's files with its
`_headers`. [CLOUDFLARE.md](CLOUDFLARE.md) has the setup (`web/wrangler.toml`), including a
small Worker that writes `client-metadata.json` for whichever host it's asked on.

### Netlify and Cloudflare Pages

Both read `_headers`, so the headers are done. Cloudflare Pages serves `index.html` for unknown
paths by itself. Netlify needs a `site/_redirects` file with one line:

```
/*  /index.html  200
```

### Caddy

```
drive.example.com {
	root * /srv/atdrive
	try_files {path} /index.html
	file_server
	header {
		Content-Security-Policy "<the policy from _headers>"
		X-Content-Type-Options nosniff
		Referrer-Policy no-referrer
		Cross-Origin-Opener-Policy same-origin
	}
	header /assets/* Cache-Control "public, max-age=31536000, immutable"
	header /sw.js Cache-Control no-cache
}
```

### nginx

```nginx
server {
    server_name drive.example.com;
    root /srv/atdrive;
    # listen 443 ssl; and your certificate

    add_header Content-Security-Policy "<the policy from _headers>" always;
    add_header X-Content-Type-Options nosniff always;
    add_header Referrer-Policy no-referrer always;
    add_header Cross-Origin-Opener-Policy same-origin always;

    location / { try_files $uri /index.html; }
    location = /sw.js { add_header Cache-Control no-cache; }
    location /assets/ { add_header Cache-Control "public, max-age=31536000, immutable"; }
}
```

(nginx's `add_header` in a `location` replaces the server's: repeat the four headers in those
two blocks, or use an `include`.)

### GitHub Pages and other hosts without settings

They work with one more file: `cp site/index.html site/404.html`, so unknown paths get the page
(with a 404 status, which browsers show anyway). They can't send headers, so the policy is only
the page's own, without `frame-ancestors`.

## Updating

Upload the new release over the old one (`configure.sh` it first). Leaving the old `assets/`
files there is harmless; their names don't collide.

People already using the page don't get it right away. Their browser keeps running the release
it installed, and checks the host for another every so often (or when they click **Check for
updates** at the bottom of the page). When it finds one, it downloads it and checks every file
against its `release.json`. Then it shows **An update to ATDrive is available**, with the new
release's version and fingerprint. Nothing changes until they click **Update**; then every tab
of the site reloads into it.

## What this protects, and what it doesn't

A page can read whatever it holds keys for, and its host can change the page. So:

- **Updates need consent.** After the first visit, the host can't change the page under someone
  using it: the service worker serves the installed release's files from the browser's cache,
  whatever the host serves now, until they accept an update.
- **You can tell which code is running.** The footer shows the installed release's version and
  fingerprint. A fingerprint names every file exactly, so if it matches the published one, the
  page is that release, byte for byte. To check a host: `curl -s https://drive.example.com/release.json | sha256sum`.
- **Releases can be rebuilt.** The build is reproducible: check out the tag, run
  `scripts/build-web-release.sh`, and compare `dist/atdrive-web-<version>.release.json` with the
  published one.
- **No third parties.** The page loads nothing from any other origin, and its policy forbids
  inline script, `eval`, and other origins' scripts, styles, frames and images. It connects only
  to atproto's servers (PDSes are anywhere, so `https:`).

Not covered:

- **The first visit trusts the host,** as any page does. Hosting it yourself means trusting no
  one else.
- **The service worker itself.** Browsers fetch `/sw.js` again on their own (at least daily) and
  replace the service worker if it changed, and the old one can't refuse. A host that changed
  `sw.js` could change everything after that. ATDrive keeps `sw.js` the same from release to
  release unless its code changes, and its SHA-256 is in every `release.json`, so anyone
  watching a host can see if it changes. Closing this needs the browser's help.
  [WAICT](https://github.com/waict-wg) (in Firefox Nightly, behind a setting, as of late 2026)
  is that: a site commits to a manifest of its files' hashes in a public log, and the browser
  refuses code that isn't in it. `release.json` is that kind of manifest, so ATDrive can adopt it
  when browsers ship it.
- **The handle resolver.** Signing in with a handle asks a service to resolve it to a DID
  (`https://bsky.social` unless built with another). That only finds the account: signing in
  happens on the account's own PDS. Signing in with a DID or a PDS's URL needs none.

## Building it yourself

From the repository, in `web/` (see `web/README.md`):

```sh
npm ci
ATDRIVE_WEB_ORIGIN=https://drive.example.com npm run build   # web/dist/, with client-metadata.json
```

Build-time settings (`VITE_HANDLE_RESOLVER`, `VITE_PLC_URL`) change the code, so a build with
them is its own release, with its own fingerprint: it won't match ATDrive's published one.
`scripts/build-web-release.sh` builds the release archive as published.

## Links

The CLI and the Mac app make share links on `my.atdrive.app` unless `web.host` in config.toml
names another host, such as yours. A link is the same on every host (`/open#at=…&key=…`): the
address and key are in the fragment, which no host sees, so any copy of the web client opens
any link.
