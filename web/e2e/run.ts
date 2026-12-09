// End to end: the reference PDS and PLC directory, run here (`@atproto/dev-env`), a plain and
// an encrypted share written on it, and the built web client opening their public links in
// Chrome; then signing in (through the PDS's own pages) to a drive with mounts and invites.
// `npm run e2e` from web/ (needs `npm install` in web/e2e, and Chrome or Chromium:
// `CHROME=/path/to/chrome` if it isn't found).

import { execFileSync, spawn } from 'node:child_process'
import { createHash } from 'node:crypto'
import { existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { TestNetworkNoAppView } from '@atproto/dev-env'
import { chromium, type Page } from 'playwright-core'
import {
  approve,
  createAccount,
  createInbox,
  deviceRecords,
  invite,
  newDevice,
  pairingCode,
  unseal,
  writeRecovery,
  writeShare,
} from './fixtures.ts'

const here = dirname(fileURLToPath(import.meta.url))
const web = join(here, '..')
const out = join(here, 'out')
mkdirSync(out, { recursive: true })

let failures = 0
let currentPage: Page | undefined
async function check(name: string, f: () => Promise<void>) {
  try {
    await f()
    console.log(`✔ ${name}`)
  } catch (e) {
    failures++
    await currentPage?.screenshot({ path: join(out, `failed-${failures}.png`) }).catch(() => {})
    console.log(`✘ ${name}\n  ${e instanceof Error ? e.message : e}`)
  }
}
function expect(condition: boolean, message: string) {
  if (!condition) throw new Error(message)
}

const net = await TestNetworkNoAppView.create({})
const pds = { url: net.pds.url }
try {
  const alice = await createAccount(pds, 'alice.test')
  const random = (n: number) => Uint8Array.from({ length: n }, (_, i) => (i * 7919 + (i >> 8)) & 0xff)
  const plain = await writeShare(pds, alice, {
    name: 'Holiday photos',
    encrypted: false,
    folders: [{ id: '3mfolder22222', name: 'Trip' }],
    files: [
      { name: 'notes.txt', parent: '3mfolder22222', contents: new TextEncoder().encode('Packing list:\n- tent\n- stove\n') },
      { name: 'big.bin', contents: random(300_000), chunkSize: 100_000 },
      { name: 'empty.txt', contents: new Uint8Array(0) },
      { name: 'readme.md', contents: new TextEncoder().encode('# Trip notes\n\n- **tent**\n- [stove](https://example.com)\n\n<script>alert(1)</script>\n') },
      { name: 'about.md', contents: new TextEncoder().encode('# About\n\nPlain *Markdown*, no HTML.\n\n![a photo](https://tracker.example/pixel.png)\n') },
    ],
  })
  const encrypted = await writeShare(pds, alice, {
    name: 'Tax papers',
    encrypted: true,
    folders: [],
    files: [
      { name: 'return.txt', contents: new TextEncoder().encode('Line 1: 42\n') },
      { name: 'scan.bin', contents: random(250_000), chunkSize: 100_000, continued: true },
    ],
    strayRecord: true,
  })

  // Signed in: bob shares a folder with alice (a member), carol has an encrypted share with its
  // link on, and alice's own drive mounts those, a share of her own, and one bob deletes.
  const bob = await createAccount(pds, 'bob.test')
  const carol = await createAccount(pds, 'carol.test')
  const recipes = await writeShare(pds, bob, {
    name: 'Recipes',
    encrypted: false,
    members: [alice.did],
    folders: [],
    files: [{ name: 'soup.txt', contents: new TextEncoder().encode('Leek and potato.\n') }],
  })
  const gone = await writeShare(pds, bob, { name: 'Old stuff', encrypted: false, members: [alice.did], folders: [], files: [] })
  const carols = await writeShare(pds, carol, {
    name: 'Carol',
    encrypted: true,
    folders: [],
    files: [{ name: 'secret.txt', contents: new TextEncoder().encode('Under the mat.\n') }],
  })
  const trip = await writeShare(pds, alice, {
    name: 'Trip',
    encrypted: false,
    members: [bob.did],
    folders: [],
    files: [{ name: 'map.bin', contents: random(150_000), chunkSize: 100_000 }],
  })
  const home = await writeShare(pds, alice, {
    name: 'Alice',
    encrypted: false,
    home: true,
    folders: [{ id: '3mdocs2222222', name: 'Docs' }],
    files: [
      { name: 'notes.txt', contents: new TextEncoder().encode('Call the plumber.\n') },
      { name: 'todo.md', parent: '3mdocs2222222', contents: new TextEncoder().encode('# Todo\n\n- taxes\n') },
    ],
    mounts: [
      { id: '3mmountbob222', name: 'From Bob', space: recipes.space },
      { id: '3mmountgone22', name: 'Old stuff', space: gone.space },
      { id: '3mmountcarol2', name: 'From Carol', space: carols.space, linkKey: carols.linkKey!, encrypted: true },
      { id: '3mmounttrip22', name: 'Trip', space: trip.space },
    ],
  })
  // Invites in alice's inbox: one share that's waiting; one she already has; one she isn't a
  // member of; one naming someone else's share. Only the first is pending.
  const garden = await writeShare(pds, bob, {
    name: 'Garden',
    encrypted: false,
    members: [alice.did],
    folders: [],
    files: [{ name: 'tomatoes.txt', contents: new TextEncoder().encode('Water daily.\n') }],
  })
  const notMine = await writeShare(pds, bob, { name: 'Private', encrypted: false, members: [carol.did], folders: [], files: [] })
  await createInbox(pds, alice)
  for (const space of [garden.space, recipes.space, notMine.space, carols.space]) await invite(pds, bob, alice.did, space)
  await fetch(`${pds.url}/xrpc/com.atproto.space.deleteSpace`, {
    method: 'POST',
    headers: { 'content-type': 'application/json', authorization: `Bearer ${bob.accessJwt}` },
    body: JSON.stringify({ space: gone.space.replace(/^at:\/\/([^/]+)\/space\//, 'at:space/$1/') }),
  })

  // Dave's drive is encrypted: his laptop (device A) holds the keys, and there's a recovery
  // key. It mounts an encrypted share of his own, with its keys.
  const dave = await createAccount(pds, 'dave.test')
  const plans = await writeShare(pds, dave, {
    name: 'Plans',
    encrypted: true,
    members: [bob.did],
    folders: [],
    files: [{ name: 'garden.txt', contents: new TextEncoder().encode('Beans by the fence.\n') }],
  })
  const daveHome = await writeShare(pds, dave, {
    name: 'Dave',
    encrypted: true,
    home: true,
    folders: [],
    files: [{ name: 'diary.txt', contents: new TextEncoder().encode('Dear diary,\n') }],
    mounts: [{ id: '3mmountplans2', name: 'Plans', space: plans.space, keyring: plans.key! }],
  })
  const laptop = newDevice('Laptop')
  await approve(pds, dave, daveHome.space, daveHome.key!, laptop, laptop)
  const recoveryKey = await writeRecovery(pds, dave, daveHome.space, daveHome.key!)

  console.log('building the web client against the local PLC directory and PDS…')
  execFileSync('npm', ['run', 'build', '--silent'], {
    cwd: web,
    env: { ...process.env, VITE_PLC_URL: net.plc.url, VITE_HANDLE_RESOLVER: net.pds.url, VITE_ALLOW_HTTP: 'true' },
    stdio: 'inherit',
  })
  const port = 4300 + Math.floor(Math.random() * 500)
  const preview = spawn(join(web, 'node_modules', '.bin', 'vite'), ['preview', '--port', String(port), '--strictPort'], {
    cwd: web,
    stdio: 'ignore',
    detached: true,
  })
  const stopPreview = () => {
    try {
      process.kill(-preview.pid!)
    } catch {
      // Already gone.
    }
  }
  process.on('exit', stopPreview)
  // 127.0.0.1: where a loopback OAuth client is sent back to (main.ts moves localhost there).
  const origin = `http://127.0.0.1:${port}`
  for (let i = 0; i < 50; i++) {
    try {
      if ((await fetch(origin)).ok) break
    } catch {
      await new Promise((r) => setTimeout(r, 200))
    }
  }

  const chrome =
    process.env.CHROME ?? ['/usr/bin/google-chrome', '/usr/bin/chromium', '/usr/bin/chromium-browser'].find(existsSync)
  const browser = await chromium.launch({ executablePath: chrome, headless: true })
  /** What the page's CSP refused, on any page (Chrome says so in the console). */
  const refused: string[] = []
  const newPage = async (options: Parameters<typeof browser.newPage>[0]) => {
    const p = await browser.newPage(options)
    p.on('console', (m) => {
      if (/Content Security Policy|Trusted ?Type/i.test(m.text())) refused.push(m.text())
    })
    return p
  }
  const page = await newPage({ viewport: { width: 1200, height: 800 } })
  currentPage = page
  page.on('pageerror', (e) => console.log('  page error:', e.message))
  const link = (space: string, key?: string) => `${origin}/open#at=${encodeURIComponent(space)}${key ? `&key=${key}` : ''}`
  /** Fetches a URL from the page (through its service worker): status and bytes. */
  const get = (p: Page, url: string, range?: string) =>
    p.evaluate(
      async ([u, r]) => {
        const response = await fetch(u!, r ? { headers: { range: r } } : {})
        return {
          status: response.status,
          bytes: Array.from(new Uint8Array(await response.arrayBuffer())),
          type: response.headers.get('content-type'),
          disposition: response.headers.get('content-disposition'),
        }
      },
      [url, range] as const,
    )
  const same = (a: number[], b: Uint8Array) => a.length === b.length && a.every((x, i) => x === b[i])
  const downloadUrl = async (p: Page, name: string) => {
    await p.getByRole('button', { name }).click()
    // This file's link: the previous file's may still be on screen until Elm renders again.
    const a = p.locator(`a[download="${name}"]`)
    await a.waitFor({ timeout: 20_000 })
    return (await a.getAttribute('href'))!
  }

  // The service worker controls the page from its first load (clients.claim): give it a moment.
  await page.goto(origin)
  await page.waitForFunction(() => navigator.serviceWorker?.controller !== null, null, { timeout: 10_000 })

  await check('a plain share opens from its link, with its owner and name', async () => {
    await page.goto(link(plain.space))
    await page.getByRole('heading', { name: 'Holiday photos' }).waitFor({ timeout: 20_000 })
    expect(await page.getByText('@alice.test').isVisible(), 'the owner is shown by handle')
    expect(await page.getByText('Not encrypted').isVisible(), 'it says it isn\'t encrypted')
    await page.screenshot({ path: join(out, 'plain-share.png') })
  })

  await check('its folders open, and a file downloads byte for byte', async () => {
    await page.getByRole('button', { name: 'Trip' }).click()
    const url = await downloadUrl(page, 'notes.txt')
    const r = await get(page, url)
    expect(r.status === 200, `status ${r.status}`)
    expect(same(r.bytes, plain.files['notes.txt']!), 'the bytes match')
    expect(r.disposition?.startsWith('attachment') ?? false, 'served as an attachment')
    const preview = page.frameLocator('iframe[title="notes.txt"]').locator('body')
    await preview.getByText('Packing list').waitFor({ timeout: 10_000 })
    await page.screenshot({ path: join(out, 'plain-file.png') })
  })

  await check('a text preview is legible in dark mode and in light', async () => {
    // What's painted, not what's styled: the plain-text page follows the browser's color scheme,
    // and the frame showed Chrome's light text on a white background once.
    const preview = page.locator('iframe[title="notes.txt"]')
    for (const scheme of ['dark', 'light'] as const) {
      await page.emulateMedia({ colorScheme: scheme })
      await page.frameLocator('iframe[title="notes.txt"]').getByText('Packing list').waitFor({ timeout: 10_000 })
      await page.waitForTimeout(200)
      const png = (await preview.screenshot()).toString('base64')
      if (scheme === 'dark') await page.screenshot({ path: join(out, 'dark-text.png') })
      const spread = await page.evaluate(async (data) => {
        const image = new Image()
        image.src = `data:image/png;base64,${data}`
        await image.decode()
        const canvas = new OffscreenCanvas(image.width, image.height)
        const context = canvas.getContext('2d')!
        context.drawImage(image, 0, 0)
        // Where the text is (its first lines, top left), clear of the frame's edges.
        const pixels = context.getImageData(4, 4, Math.min(300, image.width - 8), 60).data
        let min = 1
        let max = 0
        for (let i = 0; i < pixels.length; i += 4) {
          const l = (0.2126 * pixels[i]! + 0.7152 * pixels[i + 1]! + 0.0722 * pixels[i + 2]!) / 255
          min = Math.min(min, l)
          max = Math.max(max, l)
        }
        return max - min
      }, png)
      expect(spread > 0.5, `in ${scheme} mode the text barely stands out (luminance spread ${spread.toFixed(2)})`)
    }
    await page.emulateMedia({ colorScheme: null })
  })

  await check('a file of several chunks downloads whole, and in ranges', async () => {
    await page.getByRole('button', { name: 'Holiday photos' }).click()
    const url = await downloadUrl(page, 'big.bin')
    const whole = await get(page, url)
    expect(whole.status === 200 && same(whole.bytes, plain.files['big.bin']!), 'the whole file matches')
    const part = await get(page, url, 'bytes=99990-100009')
    expect(part.status === 206, `status ${part.status}`)
    expect(same(part.bytes, plain.files['big.bin']!.subarray(99990, 100010)), 'a range across two chunks matches')
  })

  await check('the listing sorts by size, largest first, then the other way', async () => {
    // The order once Elm has drawn it (a frame after the click).
    const order = async (want: string[]) => {
      let names: string[] = []
      for (let i = 0; i < 20; i++) {
        names = await page.locator('.listing li .name').allTextContents()
        if (names.join() === want.join()) return
        await page.waitForTimeout(100)
      }
      throw new Error(names.join(', '))
    }
    await page.getByRole('button', { name: 'Size' }).click()
    await order(['Trip', 'big.bin', 'about.md', 'readme.md', 'empty.txt'])
    await page.getByRole('button', { name: 'Size' }).click()
    await order(['Trip', 'empty.txt', 'about.md', 'readme.md', 'big.bin'])
    await page.getByRole('button', { name: 'Name' }).click()
    await order(['Trip', 'about.md', 'big.bin', 'empty.txt', 'readme.md'])
  })

  await check('Markdown renders, with no script, images as links, and its source a toggle away', async () => {
    await downloadUrl(page, 'about.md')
    const rendered = page.locator('.markdown')
    await rendered.getByRole('heading', { name: 'About' }).waitFor({ timeout: 10_000 })
    expect((await rendered.locator('img').count()) === 0, 'no image loaded')
    expect(await rendered.getByRole('link', { name: 'a photo' }).isVisible(), 'the image is a link')
    await page.getByRole('button', { name: 'Source' }).click()
    await page.frameLocator('iframe[title="about.md"]').getByText('# About').waitFor({ timeout: 10_000 })
    await page.getByRole('button', { name: 'Rendered' }).click()
    // HTML in Markdown isn't rendered: the file shows as source instead.
    await downloadUrl(page, 'readme.md')
    await page.getByText("Can't be rendered").waitFor({ timeout: 10_000 })
    await page.frameLocator('iframe[title="readme.md"]').getByText('<script>alert(1)</script>').waitFor({ timeout: 10_000 })
  })

  await check('an empty file downloads', async () => {
    const r = await get(page, await downloadUrl(page, 'empty.txt'))
    expect(r.status === 200 && r.bytes.length === 0, `status ${r.status}, ${r.bytes.length} bytes`)
  })

  await check('an encrypted share opens with its link key, its names decrypted', async () => {
    await page.goto(link(encrypted.space, encrypted.linkKey))
    await page.getByRole('heading', { name: 'Tax papers' }).waitFor({ timeout: 20_000 })
    expect(await page.getByText('Encrypted', { exact: true }).isVisible(), 'it says it\'s encrypted')
    expect(await page.getByText('1 item can\'t be read').isVisible(), 'the record it can\'t read is counted, not dropped')
    await page.screenshot({ path: join(out, 'encrypted-share.png') })
  })

  await check('its files decrypt, a chunk list in continuation records included', async () => {
    const small = await get(page, await downloadUrl(page, 'return.txt'))
    expect(same(small.bytes, encrypted.files['return.txt']!), 'return.txt matches')
    const big = await get(page, await downloadUrl(page, 'scan.bin'))
    expect(same(big.bytes, encrypted.files['scan.bin']!), 'scan.bin matches')
    const part = await get(page, await downloadUrl(page, 'scan.bin'), 'bytes=-1000')
    expect(part.status === 206 && same(part.bytes, encrypted.files['scan.bin']!.subarray(249_000)), 'a suffix range matches')
  })

  await check('an encrypted share without its key says so', async () => {
    await page.goto(link(encrypted.space))
    await page.getByRole('heading', { name: 'This link is missing its key' }).waitFor({ timeout: 20_000 })
    await page.screenshot({ path: join(out, 'missing-key.png') })
  })

  await check('a wrong key is refused', async () => {
    await page.goto(link(encrypted.space, plain.space.length ? 'A'.repeat(43) : ''))
    await page.getByRole('heading', { name: 'This link no longer opens the share' }).waitFor({ timeout: 20_000 })
  })

  await check('a plain share opened with a key is refused (a downgrade)', async () => {
    await page.goto(link(plain.space, encrypted.linkKey))
    await page.getByRole('heading', { name: 'This share isn\'t what its link says' }).waitFor({ timeout: 20_000 })
  })

  await check('a space that isn\'t public says it isn\'t shared', async () => {
    await fetch(`${pds.url}/xrpc/com.atproto.space.updateSpace`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', authorization: `Bearer ${alice.accessJwt}` },
      body: JSON.stringify({
        space: plain.space.replace(/^at:\/\/([^/]+)\/space\//, 'at:space/$1/'),
        policy: { $type: 'com.atproto.memberspace.policy', publicRead: false },
      }),
    })
    await page.goto(`${origin}/`)
    await page.goto(link(plain.space))
    await page.getByRole('heading', { name: 'Not shared, or no longer there' }).waitFor({ timeout: 20_000 })
  })

  await check('the start page opens a pasted atdrive:// link', async () => {
    await page.goto(`${origin}/`)
    await page.getByLabel('Link').fill(`atdrive://open?at=${encodeURIComponent(encrypted.space)}#${encrypted.linkKey}`)
    await page.screenshot({ path: join(out, 'home.png') })
    await page.getByRole('button', { name: 'Open' }).click()
    await page.getByRole('heading', { name: 'Tax papers' }).waitFor({ timeout: 20_000 })
    expect(page.url().includes('/open#at='), 'the address is the share\'s page')
  })

  // MARK: Signed in

  const signedIn = await newPage({ viewport: { width: 1200, height: 800 } })
  currentPage = signedIn
  signedIn.on('pageerror', (e) => console.log('  page error:', e.message))
  const openFolder = async (name: string) => {
    await signedIn.getByRole('button', { name: new RegExp(`^${name}( |$)`) }).click()
    await signedIn.getByRole('heading', { name: new RegExp(`${name}$`) }).waitFor({ timeout: 20_000 })
  }
  const home$ = async () => {
    await signedIn.getByRole('button', { name: 'My drive' }).click()
    await signedIn.getByRole('heading', { name: 'My drive' }).waitFor({ timeout: 20_000 })
  }

  /** Signs in through the PDS's own pages (its password, then authorizing this app). */
  const signIn = async (p: Page, handle: string) => {
    await p.goto(`${origin}/`)
    await p.getByLabel('Handle').fill(handle)
    await p.getByRole('button', { name: 'Sign in' }).click()
    await p.locator('input[name=password]').waitFor({ timeout: 20_000 })
    await p.locator('input[name=password]').fill('password')
    await p.getByRole('button', { name: 'Sign in' }).click()
    const trust = p.getByRole('checkbox', { name: /trust this app/ })
    await trust.waitFor({ timeout: 20_000 })
    await trust.check()
    await p.getByRole('button', { name: 'Authorize' }).click()
  }

  await check('signing in goes through the PDS and lands on your drive', async () => {
    await signIn(signedIn, 'alice.test')
    await signedIn.getByRole('heading', { name: 'My drive' }).waitFor({ timeout: 30_000 })
    expect(await signedIn.getByText('@alice.test').isVisible(), 'the account is shown')
    expect(new URL(signedIn.url()).pathname === '/', `back at / (${signedIn.url()})`)
    await signedIn.screenshot({ path: join(out, 'my-drive.png') })
  })

  await check('shares waiting for you are listed, and open as a member', async () => {
    const pending = signedIn.getByRole('region', { name: 'Shared with you' })
    await pending.getByRole('link', { name: 'Garden' }).waitFor({ timeout: 30_000 })
    const items = await pending.locator('li').count()
    expect(items === 1, `${items} pending (only Garden should be)`)
    expect(await pending.getByText('@bob.test').isVisible(), 'from bob')
    await signedIn.screenshot({ path: join(out, 'pending.png') })
    await pending.getByRole('link', { name: 'Garden' }).click()
    await signedIn.getByRole('heading', { name: 'Garden' }).waitFor({ timeout: 20_000 })
    const r = await get(signedIn, await downloadUrl(signedIn, 'tomatoes.txt'))
    expect(same(r.bytes, garden.files['tomatoes.txt']!), 'tomatoes.txt matches')
    await signedIn.goto(`${origin}/`)
    await signedIn.getByRole('heading', { name: 'My drive' }).waitFor({ timeout: 30_000 })
  })

  await check('your own files download, through your PDS', async () => {
    const r = await get(signedIn, await downloadUrl(signedIn, 'notes.txt'))
    expect(same(r.bytes, home.files['notes.txt']!), 'notes.txt matches')
    await openFolder('Docs')
    const md = await get(signedIn, await downloadUrl(signedIn, 'todo.md'))
    expect(same(md.bytes, home.files['todo.md']!), 'todo.md matches')
    await home$()
  })

  await check("a share you're a member of opens in its folder, with a member's credential", async () => {
    await openFolder('From Bob')
    const r = await get(signedIn, await downloadUrl(signedIn, 'soup.txt'))
    expect(same(r.bytes, recipes.files['soup.txt']!), 'soup.txt matches')
    await signedIn.screenshot({ path: join(out, 'mounted-share.png') })
    await home$()
  })

  await check('an encrypted share mounted from its link decrypts', async () => {
    await openFolder('From Carol')
    const r = await get(signedIn, await downloadUrl(signedIn, 'secret.txt'))
    expect(same(r.bytes, carols.files['secret.txt']!), 'secret.txt matches')
    await home$()
  })

  await check('your own share opens through your PDS', async () => {
    await openFolder('Trip')
    const r = await get(signedIn, await downloadUrl(signedIn, 'map.bin'))
    expect(same(r.bytes, trip.files['map.bin']!), 'map.bin matches')
    await home$()
  })

  await check("a mount that can't be read is held, with why, not shown empty", async () => {
    await openFolder('Old stuff')
    await signedIn.getByRole('alert').filter({ hasText: 'Deleted' }).waitFor({ timeout: 10_000 })
    await signedIn.screenshot({ path: join(out, 'held-mount.png') })
    await home$()
  })

  await check('a reload stays signed in', async () => {
    await signedIn.reload()
    await signedIn.getByRole('heading', { name: 'My drive' }).waitFor({ timeout: 30_000 })
  })

  await check('signing out forgets the session and everything with it', async () => {
    await signedIn.getByRole('button', { name: 'Sign out' }).click()
    await signedIn.getByLabel('Handle').waitFor({ timeout: 20_000 })
    const databases = await signedIn.evaluate(async () => (await indexedDB.databases()).map((d) => d.name))
    expect(!databases.includes('atdrive-auth'), `databases left: ${databases.join(', ')}`)
    await signedIn.reload()
    await signedIn.getByLabel('Handle').waitFor({ timeout: 20_000 })
    expect(!(await signedIn.getByText('@alice.test').isVisible()), 'no account shown')
  })

  // MARK: An encrypted drive

  const daves = await newPage({ viewport: { width: 1200, height: 800 } })
  currentPage = daves
  daves.on('pageerror', (e) => console.log('  page error:', e.message))
  /** The browser's own device record: the one that isn't the laptop's or the recovery record. */
  const browserDevice = async () => {
    for (let i = 0; i < 50; i++) {
      const records = await deviceRecords(pds, dave, daveHome.space)
      const found = Object.entries(records).find(([rkey]) => rkey !== laptop.id && rkey !== 'recovery')
      if (found) return { id: found[0], record: found[1], publicKey: new Uint8Array(Buffer.from(found[1].publicKey.$bytes, 'base64')) }
      await new Promise((r) => setTimeout(r, 200))
    }
    throw new Error("the browser's device record never appeared")
  }
  const shown = async (p: Page, label: string) => (await p.locator('.field', { hasText: label }).locator('.code').textContent())?.trim()

  await check('an encrypted drive is locked on a new browser', async () => {
    await signIn(daves, 'dave.test')
    await daves.getByRole('heading', { name: 'Your drive is encrypted' }).waitFor({ timeout: 30_000 })
    expect(await daves.getByLabel('Recovery key').isVisible(), 'the recovery key is offered')
    await daves.screenshot({ path: join(out, 'locked.png') })
  })

  let device: Awaited<ReturnType<typeof browserDevice>> | undefined
  await check('asking to be approved shows the request code for its key', async () => {
    await daves.getByRole('button', { name: 'Ask to approve this browser' }).click()
    await daves.getByRole('heading', { name: 'Waiting for approval' }).waitFor({ timeout: 20_000 })
    device = await browserDevice()
    expect(device.record.keyring === undefined, 'its record has no keyring yet')
    const want = pairingCode('atdrive pairing request v3', daveHome.space, [device.publicKey])
    const code = await shown(daves, 'Request code')
    expect(code === want, `shows ${code}, the laptop computes ${want}`)
    await daves.screenshot({ path: join(out, 'waiting.png') })
  })

  await check("a keyring from a device that isn't the drive's is refused", async () => {
    // Its server, say: it can wrap a keyring for the browser's key, and make up a roster entry,
    // but not seal one with the drive's key.
    const rogue = newDevice('Not a device')
    await approve(pds, dave, daveHome.space, daveHome.key!, rogue, { id: device!.id, name: 'Me', publicKey: device!.publicKey }, {
      sealWith: new Uint8Array(32).fill(7),
    })
    await daves.getByRole('heading', { name: /weren't taken/ }).waitFor({ timeout: 20_000 })
    await daves.screenshot({ path: join(out, 'refused.png') })
  })

  await check('approved by the laptop, it shows the approval code, then opens the drive', async () => {
    await daves.getByRole('button', { name: 'Ask to approve this browser again' }).click()
    await daves.getByRole('heading', { name: 'Waiting for approval' }).waitFor({ timeout: 20_000 })
    await approve(pds, dave, daveHome.space, daveHome.key!, laptop, { id: device!.id, name: 'Chrome', publicKey: device!.publicKey })
    await daves.getByRole('heading', { name: 'Approved by Laptop' }).waitFor({ timeout: 20_000 })
    const want = pairingCode('atdrive pairing approval v3', daveHome.space, [laptop.publicKey, device!.publicKey])
    const code = await shown(daves, 'Approval code')
    expect(code === want, `shows ${code}, the laptop shows ${want}`)
    await daves.screenshot({ path: join(out, 'approved.png') })
    await daves.getByRole('button', { name: 'Codes match' }).click()
    await daves.getByRole('heading', { name: 'My drive' }).waitFor({ timeout: 30_000 })
    const r = await get(daves, await downloadUrl(daves, 'diary.txt'))
    expect(same(r.bytes, daveHome.files['diary.txt']!), 'diary.txt decrypts')
    await daves.screenshot({ path: join(out, 'encrypted-drive.png') })
  })

  await check('its own encrypted share, mounted with its keys, decrypts', async () => {
    await daves.getByRole('button', { name: /^Plans( |$)/ }).click()
    await daves.getByRole('heading', { name: /Plans$/ }).waitFor({ timeout: 20_000 })
    const r = await get(daves, await downloadUrl(daves, 'garden.txt'))
    expect(same(r.bytes, plans.files['garden.txt']!), 'garden.txt decrypts')
  })

  await check('a reload stays unlocked', async () => {
    await daves.reload()
    await daves.getByRole('heading', { name: 'My drive' }).waitFor({ timeout: 30_000 })
  })

  await check('the recovery key enrolls another browser, as the Mac does', async () => {
    const other = await newPage({ viewport: { width: 1200, height: 800 } })
    currentPage = other
    await signIn(other, 'dave.test')
    await other.getByRole('heading', { name: 'Your drive is encrypted' }).waitFor({ timeout: 30_000 })
    const typo = (recoveryKey[0] === 'A' ? 'B' : 'A') + recoveryKey.slice(1)
    await other.getByLabel('Recovery key').fill(typo)
    await other.getByRole('button', { name: 'Unlock' }).click()
    await other.getByRole('alert').filter({ hasText: 'typo' }).waitFor({ timeout: 20_000 })
    await other.getByLabel('Recovery key').fill(recoveryKey.toLowerCase().replace(/-/g, ' '))
    await other.getByRole('button', { name: 'Unlock' }).click()
    await other.getByRole('heading', { name: 'My drive' }).waitFor({ timeout: 30_000 })
    const r = await get(other, await downloadUrl(other, 'diary.txt'))
    expect(same(r.bytes, daveHome.files['diary.txt']!), 'diary.txt decrypts')
    // Its record, as the drive's other devices read it: wrapped by itself, and in the roster.
    const records = await deviceRecords(pds, dave, daveHome.space)
    const [id, record] = Object.entries(records).find(([rkey, r]) => rkey !== laptop.id && rkey !== device!.id && rkey !== 'recovery')!
    expect(record.keyring.sender.$bytes.replace(/=+$/, '') === record.publicKey.$bytes.replace(/=+$/, ''), 'wrapped by itself')
    const member = await unseal(daveHome.key!, record.member, daveHome.space, 'app.atdrive.device', id)
    expect(member.id === id && member.publicKey.$bytes.replace(/=+$/, '') === record.publicKey.$bytes.replace(/=+$/, ''), 'its membership names it')
    await other.close()
    currentPage = daves
  })

  await check('signing out forgets the device', async () => {
    await daves.getByRole('button', { name: 'Sign out' }).click()
    await daves.getByLabel('Handle').waitFor({ timeout: 20_000 })
    const databases = await daves.evaluate(async () => (await indexedDB.databases()).map((d) => d.name))
    expect(!databases.includes('atdrive-device'), `databases left: ${databases.join(', ')}`)
  })

  // Trust and updates (#105): the page runs the release it installed until the person accepts
  // another, whatever the host serves.
  const dist = join(web, 'dist')
  const sha256 = (bytes: string | Buffer) => createHash('sha256').update(bytes).digest('hex')
  const grouped = (fingerprint: string) => fingerprint.slice(0, 32).replace(/(.{4})(?=.)/g, '$1 ')
  const original = { release: readFileSync(join(dist, 'release.json')), index: readFileSync(join(dist, 'index.html'), 'utf8') }
  /** The host deploys another release: index.html changed, listed in a new release.json. */
  const deploy = (version: string, { list = true } = {}) => {
    const release = JSON.parse(original.release.toString()) as { version: string; files: Record<string, string> }
    const index = original.index.replace('<title>ATDrive</title>', `<title>ATDrive</title><!-- ${version} -->`)
    writeFileSync(join(dist, 'index.html'), index)
    release.version = version
    // Unlisted: release.json says index.html is still the old one, so it doesn't check out.
    if (list) release.files['/index.html'] = sha256(index)
    const bytes = JSON.stringify(release, null, 2) + '\n'
    writeFileSync(join(dist, 'release.json'), bytes)
    return sha256(bytes)
  }
  const updates = await newPage({ viewport: { width: 1200, height: 800 } })
  currentPage = updates
  const runs = (p: Page, version: string) => p.evaluate((v) => document.documentElement.innerHTML.includes(`<!-- ${v} -->`), version)

  try {
    await check('the page comes from the installed release, which the footer names by fingerprint', async () => {
      await updates.goto(`${origin}/`)
      await updates.waitForFunction(() => navigator.serviceWorker?.controller !== null, null, { timeout: 10_000 })
      const foot = updates.locator('footer')
      await foot.getByText(grouped(sha256(original.release))).waitFor({ timeout: 10_000 })
      deploy('9.0.0')
      await updates.reload()
      await foot.getByText(grouped(sha256(original.release))).waitFor({ timeout: 10_000 })
      expect(!(await runs(updates, '9.0.0')), 'the host\'s new index.html is not what runs')
    })

    await check('a release whose files don\'t match its release.json is not offered', async () => {
      deploy('9.0.1', { list: false })
      await updates.getByRole('button', { name: 'Check for updates' }).click()
      await updates.locator('footer').getByText('Up to date').waitFor({ timeout: 20_000 })
      expect(!(await updates.getByRole('region', { name: 'Update' }).isVisible()), 'no update offered')
    })

    await check('an update waits for consent, then runs', async () => {
      const fingerprint = deploy('9.0.0')
      await updates.reload()
      await updates.getByRole('button', { name: 'Check for updates' }).click()
      const banner = updates.getByRole('region', { name: 'Update' })
      await banner.getByText('ATDrive 9.0.0 is available').waitFor({ timeout: 20_000 })
      expect(await banner.getByText(grouped(fingerprint)).isVisible(), 'the banner shows its fingerprint')
      await updates.screenshot({ path: join(out, 'update.png') })
      // Put off: the footer keeps it, and a reload still runs the installed release (and asks again).
      await banner.getByRole('button', { name: 'Not now' }).click()
      await updates.locator('footer').getByRole('button', { name: 'update' }).waitFor({ timeout: 5_000 })
      await updates.reload()
      expect(!(await runs(updates, '9.0.0')), 'put off, it still runs the installed release')
      await banner.getByRole('button', { name: 'Update' }).click()
      await updates.locator('footer').getByText(grouped(fingerprint)).waitFor({ timeout: 20_000 })
      expect(await runs(updates, '9.0.0'), 'after the yes, it runs the new release')
    })
  } finally {
    writeFileSync(join(dist, 'release.json'), original.release)
    writeFileSync(join(dist, 'index.html'), original.index)
  }

  await check('the CSP refused nothing', async () => {
    expect(refused.length === 0, refused.join('\n'))
  })

  await browser.close()
  stopPreview()
} finally {
  await net.close()
}
console.log(failures ? `${failures} failed` : 'all passed')
process.exit(failures ? 1 : 0)
