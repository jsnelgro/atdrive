// End to end: the reference PDS and PLC directory, run here (`@atproto/dev-env`), a plain and
// an encrypted share written on it, and the built web client opening their public links in
// Chrome; then signing in (through the PDS's own pages) to a drive with mounts and invites.
// `npm run e2e` from web/ (needs `npm install` in web/e2e, and Chrome or Chromium:
// `CHROME=/path/to/chrome` if it isn't found).

import { execFileSync, spawn } from 'node:child_process'
import { createHash } from 'node:crypto'
import { existsSync, mkdirSync, readdirSync, readFileSync, writeFileSync } from 'node:fs'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { TestNetworkNoAppView } from '@atproto/dev-env'
import { chromium, type Page } from 'playwright-core'
import {
  addFile,
  approve,
  chunkID,
  createAccount,
  createAppSpace,
  deleteNode,
  createInbox,
  deviceRecords,
  invite,
  newDevice,
  pairingCode,
  publishLexicons,
  records,
  setProfile,
  unseal,
  uploadBlob,
  writeAppRecord,
  writeRecovery,
  writeShare,
} from './fixtures.ts'
import { profile } from './profile.ts'
import { pdf, png, wav } from './samples.ts'

const here = dirname(fileURLToPath(import.meta.url))
const web = join(here, '..')
const out = join(here, 'out')
mkdirSync(out, { recursive: true })

let failures = 0
let currentPage: Page | undefined
async function check(name: string, f: () => Promise<void>) {
  if (process.env.E2E_ONLY && !new RegExp(process.env.E2E_ONLY).test(name)) return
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
  // ATDrive's lexicons, published as in production, where `_lexicon.atdrive.app` names the
  // account: here the PDS is told it instead (its `lexiconDidAuthority` setting). Sign-in names
  // ATDrive's space types, which the PDS looks up for the consent screen.
  const lexiconsDir = join(here, '../../lexicons/app/atdrive')
  const publisher = await createAccount(pds, 'lexicons.test')
  await publishLexicons(
    pds,
    publisher,
    readdirSync(lexiconsDir)
      .filter((f) => f.endsWith('.json'))
      .map((f) => JSON.parse(readFileSync(join(lexiconsDir, f), 'utf8'))),
  )
  ;(net.pds.ctx.cfg.lexicon as { didAuthority?: string }).didAuthority = publisher.did
  const alice = await createAccount(pds, 'alice.test')
  await setProfile(pds, alice, { displayName: 'Alice', avatar: png(96, [64, 150, 190]), type: 'image/png' })
  const random = (n: number) => Uint8Array.from({ length: n }, (_, i) => (i * 7919 + (i >> 8)) & 0xff)
  const plain = await writeShare(pds, alice, {
    name: 'Holiday photos',
    encrypted: false,
    folders: [{ id: '3mfolder22222', name: 'Trip' }],
    files: [
      { name: 'notes.txt', parent: '3mfolder22222', contents: new TextEncoder().encode('Packing list:\n- tent\n- stove\n') },
      { name: 'packing.ts', parent: '3mfolder22222', contents: new TextEncoder().encode('// What to bring\nconst items = ["tent", 2]\n') },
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

  // A large folder (`E2E_BIG` files, 5,000 unless set): one blob, shared by every file.
  const bigCount = Number(process.env.E2E_BIG ?? 5000)
  console.log(`writing a share of ${bigCount} files…`)
  const big = await writeShare(pds, alice, {
    name: 'Big folder',
    encrypted: false,
    folders: [],
    files: Array.from({ length: bigCount }, (_, i) => ({ name: `file ${i}.txt`, contents: new TextEncoder().encode('same\n') })),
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
    folders: [
      { id: '3mdocs2222222', name: 'Docs' },
      { id: '3mmedia222222', name: 'Media' },
    ],
    files: [
      { name: 'notes.txt', contents: new TextEncoder().encode('Call the plumber.\n') },
      { name: 'todo.md', parent: '3mdocs2222222', contents: new TextEncoder().encode('# Todo\n\n- taxes\n') },
      { name: 'Annual report.pdf', parent: '3mmedia222222', contents: pdf(3) },
      { name: 'pixel.png', parent: '3mmedia222222', contents: png(4) },
      { name: 'tone.wav', parent: '3mmedia222222', contents: wav(1) },
      { name: 'app.ts', parent: '3mmedia222222', contents: new TextEncoder().encode('export const answer = 42 // the answer\n') },
      { name: 'plan.md', parent: '3mmedia222222', contents: new TextEncoder().encode('# Plan\n\nRead the *report*.\n') },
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

  // Other apps' spaces, for the Spaces folder: alice's board, where bob posted a note with a
  // picture too; bob's, where alice posted; and carol's, which lets only another app read it.
  const board = await createAppSpace(pds, alice, { type: 'my.bulletin.board', key: 'home', members: [bob.did] })
  await writeAppRecord(pds, alice, board, {
    collection: 'my.bulletin.note',
    rkey: '3mnotealice22',
    value: { text: 'Milk', createdAt: '2026-12-01T09:00:00.000Z' },
  })
  const picture = png(24, [200, 90, 60])
  await writeAppRecord(pds, bob, board, {
    collection: 'my.bulletin.note',
    rkey: '3mnotebob2222',
    value: { text: 'Eggs', image: await uploadBlob(pds, bob, picture, 'image/png'), createdAt: '2026-12-02T09:00:00.000Z' },
  })
  const kitchen = await createAppSpace(pds, bob, { type: 'my.bulletin.board', key: 'kitchen', members: [alice.did] })
  await writeAppRecord(pds, alice, kitchen, { collection: 'my.bulletin.note', rkey: '3mnotekitch22', value: { text: 'Fix the tap' } })
  const attic = await createAppSpace(pds, carol, {
    type: 'my.bulletin.board',
    key: 'attic',
    members: [alice.did],
    allowedApps: ['https://other.example/client-metadata.json'],
  })
  await writeAppRecord(pds, carol, attic, { collection: 'my.bulletin.note', rkey: '3mnoteattic22', value: { text: 'Boxes' } })
  await writeAppRecord(pds, alice, attic, { collection: 'my.bulletin.note', rkey: '3mnoteattic23', value: { text: 'Lamp' } })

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
  const profilePort = 9300 + Math.floor(Math.random() * 300)
  const browser = await chromium.launch({
    executablePath: chrome,
    headless: true,
    args: process.env.E2E_PROFILE ? [`--remote-debugging-port=${profilePort}`] : [],
  })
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
  /** Opens a file and takes its download link from its menu (⋮ on the preview). */
  const downloadUrl = async (p: Page, name: string) => {
    await p.getByRole('link', { name }).click()
    // This file's preview: the previous file's may still be on screen until Elm renders again.
    await p.locator('.file-head').getByText(name, { exact: true }).waitFor({ timeout: 20_000 })
    await p.locator('#menu-for-file').click()
    const a = p.locator(`.menu a[download="${name}"]`)
    await a.waitFor({ timeout: 20_000 })
    const href = (await a.getAttribute('href'))!
    await p.keyboard.press('Escape')
    await p.locator('.menu').waitFor({ state: 'detached', timeout: 5_000 })
    return href
  }
  /** Keeps the folder that's open offline, from its menu. */
  const keepFolder = async (p: Page) => {
    await p.locator('#menu-for-folder').click()
    await p.getByRole('menuitem', { name: 'Keep offline' }).click()
    await p.locator('.share-head .kept-note').waitFor({ timeout: 10_000 })
  }

  /** Waits for the address to be what's wanted (written as typing pauses, or as a key moves). */
  const addressIs = async (p: Page, want: (url: URL) => boolean, what: string) => {
    for (const start = Date.now(); Date.now() - start < 10_000; await p.waitForTimeout(100)) if (want(new URL(p.url()))) return
    throw new Error(`the address never ${what} (${p.url()})`)
  }
  /** Waits for the keyboard's focus to be on a row with `text` in it. */
  const focusOn = (p: Page, text: string) =>
    p.waitForFunction((t) => document.activeElement?.classList.contains('row') && document.activeElement.textContent?.includes(t), text, { timeout: 10_000 })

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
    await page.getByRole('link', { name: 'Trip' }).click()
    const url = await downloadUrl(page, 'notes.txt')
    const r = await get(page, url)
    expect(r.status === 200, `status ${r.status}`)
    expect(same(r.bytes, plain.files['notes.txt']!), 'the bytes match')
    expect(r.disposition?.startsWith('attachment') ?? false, 'served as an attachment')
    await page.locator('.preview.source').getByText('Packing list').waitFor({ timeout: 10_000 })
    await page.screenshot({ path: join(out, 'plain-file.png') })
  })

  await check('a text preview is legible in dark mode and in light', async () => {
    // What's painted, not what's styled: a text preview once showed light text on white.
    const preview = page.locator('.preview.source')
    for (const scheme of ['dark', 'light'] as const) {
      await page.emulateMedia({ colorScheme: scheme })
      await preview.getByText('Packing list').waitFor({ timeout: 10_000 })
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

  await check('where you are is in the address, and Back and Forward go there', async () => {
    const path = (url: URL) => url.hash.match(/&path=([^&]*)/)?.[1]
    // Opened before: Trip, then notes.txt in it.
    expect(path(new URL(page.url())) === '/Trip/notes.txt', `the address has the file (${page.url()})`)
    expect(new URL(page.url()).hash.includes('at='), 'and still the share')
    await page.goBack()
    await page.waitForURL((url) => path(url) === '/Trip', { timeout: 10_000 })
    await page.locator('.preview.source').waitFor({ state: 'detached', timeout: 10_000 })
    await page.goBack()
    await page.waitForURL((url) => path(url) === undefined, { timeout: 10_000 })
    await page.getByRole('link', { name: 'Trip' }).waitFor({ timeout: 10_000 })
    await page.goForward()
    await page.goForward()
    await page.waitForURL((url) => path(url) === '/Trip/notes.txt', { timeout: 10_000 })
    await page.locator('.preview.source').getByText('Packing list').waitFor({ timeout: 10_000 })
    expect((await page.title()).startsWith('notes.txt · Holiday photos'), `the title says where (${await page.title()})`)
  })

  await check('a copied address opens where it was, in a new tab', async () => {
    const copy = await newPage({ viewport: { width: 1200, height: 800 } })
    try {
      await copy.goto(page.url())
      await copy.locator('.preview.source').getByText('Packing list').waitFor({ timeout: 20_000 })
      expect(await copy.getByRole('link', { name: 'Holiday photos' }).isVisible(), 'in Trip, under the share')
      await copy.goto(`${link(plain.space)}&path=/Trip/gone.txt`)
      await copy.getByRole('alert').filter({ hasText: "/Trip/gone.txt isn't here" }).waitFor({ timeout: 20_000 })
      expect(await copy.getByRole('link', { name: 'notes.txt' }).isVisible(), 'as far as it goes: Trip')
    } finally {
      await copy.close()
    }
  })

  await check('a file of several chunks downloads whole, and in ranges', async () => {
    await page.getByRole('link', { name: 'Holiday photos' }).click()
    const url = await downloadUrl(page, 'big.bin')
    // No preview: what it is, by its icon, kind and size, and Download.
    await page.locator('.preview.none').getByText('BIN file · 300 KB').waitFor({ timeout: 10_000 })
    await page.screenshot({ path: join(out, 'no-preview.png') })
    const whole = await get(page, url)
    expect(whole.status === 200 && same(whole.bytes, plain.files['big.bin']!), 'the whole file matches')
    const part = await get(page, url, 'bytes=99990-100009')
    expect(part.status === 206, `status ${part.status}`)
    expect(same(part.bytes, plain.files['big.bin']!.subarray(99990, 100010)), 'a range across two chunks matches')
  })

  await check('after a hard reload, files are served at once', async () => {
    // Shift+Reload loads the page without its service worker: files waited 15 s, then weren't served.
    const cdp = await page.context().newCDPSession(page)
    await cdp.send('Page.reload', { ignoreCache: true })
    await cdp.detach()
    await page.getByRole('link', { name: 'big.bin' }).waitFor({ timeout: 20_000 })
    await page.waitForFunction(() => navigator.serviceWorker.controller !== null, null, { timeout: 5_000 })
    const start = Date.now()
    const url = await downloadUrl(page, 'big.bin')
    expect(Date.now() - start < 10_000, `the file took ${Date.now() - start} ms to be ready`)
    const whole = await get(page, url)
    expect(whole.status === 200 && same(whole.bytes, plain.files['big.bin']!), 'the whole file matches')
  })

  await check('the listing sorts by size, largest first, then the other way', async () => {
    // The order once Elm has drawn it (a frame after the click).
    const order = async (want: string[]) => {
      let names: string[] = []
      for (let i = 0; i < 20; i++) {
        names = await page.locator('.listing li .name .title').allTextContents()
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
    await page.locator('.preview.source').getByText('# About').waitFor({ timeout: 10_000 })
    await page.getByRole('button', { name: 'Rendered' }).click()
    // HTML in Markdown isn't rendered: the file shows as source instead.
    await downloadUrl(page, 'readme.md')
    await page.getByText("Can't be rendered").waitFor({ timeout: 10_000 })
    await page.locator('.preview.source').getByText('<script>alert(1)</script>').waitFor({ timeout: 10_000 })
    expect((await page.locator('.markdown script, .preview script').count()) === 0, 'no script element')
  })

  await check('code is highlighted, as text: nothing in it runs', async () => {
    await page.getByRole('link', { name: 'Trip' }).click()
    await downloadUrl(page, 'packing.ts')
    const code = page.locator('.preview.source')
    await code.locator('.tok-k', { hasText: 'const' }).waitFor({ timeout: 10_000 })
    expect((await code.locator('.tok-c').textContent()) === '// What to bring', 'the comment')
    expect((await code.locator('.tok-s').textContent()) === '"tent"', 'the string')
    expect((await code.locator('.tok-n').textContent()) === '2', 'the number')
    await page.screenshot({ path: join(out, 'code.png') })
    await page.getByRole('link', { name: 'Holiday photos' }).click()
  })

  await check('a share searches by name as you type, and the address says what for', async () => {
    await page.goto(link(plain.space))
    await page.getByRole('link', { name: 'Trip' }).waitFor({ timeout: 20_000 })
    await page.locator('body').press('/')
    expect(await page.evaluate(() => document.activeElement?.id === 'search'), '/ goes to the search box')
    await page.keyboard.type('pack')
    const found = page.locator('.rows.results')
    await found.getByRole('link', { name: /packing\.ts/ }).waitFor({ timeout: 10_000 })
    expect(await found.getByText('Holiday photos / Trip').first().isVisible(), 'each result says where it is')
    expect((await found.locator('li').count()) === 1, 'only what matches')
    await addressIs(page, (url) => url.hash.includes('&q=pack'), 'changed')
    await page.screenshot({ path: join(out, 'search-share.png') })
    // Down to the results, Enter opens one (in its folder); Back is the search again.
    await page.keyboard.press('ArrowDown')
    await focusOn(page, 'packing.ts')
    await page.keyboard.press('Enter')
    await addressIs(page, (url) => url.hash.includes('&path=/Trip/packing.ts') && !url.hash.includes('q='), 'changed')
    // The page, not only the address (which changes first): opened in its folder, no search.
    const opened = page.getByRole('heading', { name: 'packing.ts' })
    await opened.waitFor({ timeout: 10_000 })
    await page.locator('.rows:not(.results)').waitFor({ timeout: 10_000 })
    await page.goBack()
    // And the page again, once it has heard of Back (which comes after the address changes):
    // typing before that would be undone by it.
    await opened.waitFor({ state: 'detached', timeout: 10_000 })
    await found.getByRole('link', { name: /packing\.ts/ }).waitFor({ timeout: 10_000 })
    expect((await page.locator('#search').inputValue()) === 'pack', 'the search box has it again')
    // A filter alone lists what's in the share of that kind.
    await page.locator('#search').fill('')
    await page.locator('select.filter.kind').selectOption('document')
    await addressIs(page, (url) => url.hash.includes('&kind=document') && !url.hash.includes('q='), 'changed')
    const names = (await found.locator('.title').allTextContents()).sort()
    expect(names.join() === ['about.md', 'empty.txt', 'notes.txt', 'packing.ts', 'readme.md'].join(), `documents: ${names.join(', ')}`)
    await page.getByRole('button', { name: 'Clear' }).click()
    await addressIs(page, (url) => !url.hash.includes('kind='), 'changed')
    await page.locator('.rows:not(.results)').waitFor({ timeout: 10_000 })
  })

  await check('the keyboard moves through the list, opens, and goes back up', async () => {
    await page.locator('#search').focus()
    await page.keyboard.press('ArrowDown')
    // The first row: Trip.
    await focusOn(page, 'Trip')
    await page.keyboard.press('Enter')
    await addressIs(page, (url) => url.hash.endsWith('&path=/Trip'), 'changed')
    await focusOn(page, 'notes.txt')
    await page.keyboard.press('ArrowDown')
    await focusOn(page, 'packing.ts')
    await page.keyboard.press(' ')
    await addressIs(page, (url) => url.hash.endsWith('&path=/Trip/packing.ts'), 'changed')
    await page.locator('.preview.source').waitFor({ timeout: 10_000 })
    await page.keyboard.press('Escape')
    await addressIs(page, (url) => url.hash.endsWith('&path=/Trip'), 'changed')
    await page.keyboard.press('Backspace')
    await addressIs(page, (url) => !url.hash.includes('path='), 'changed')
    // Back up, the keyboard is on the folder it came from.
    await focusOn(page, 'Trip')
  })

  await check('with nothing focused the keys work the list; j and k move, and an open preview follows them', async () => {
    // Nothing has the keyboard (as after a click on the page's background): the list's keys
    // still work it, from the row it was on.
    await page.goto(link(plain.space))
    await page.getByRole('link', { name: 'Trip' }).waitFor({ timeout: 20_000 })
    await page.evaluate(() => (document.activeElement as HTMLElement | null)?.blur())
    await page.keyboard.press('j')
    await focusOn(page, 'about.md')
    await page.keyboard.press(' ')
    await addressIs(page, (url) => url.hash.endsWith('&path=/about.md'), 'changed')
    await page.locator('.markdown').waitFor({ timeout: 10_000 })
    // Moving previews where it goes, and the address follows once the keys pause.
    await page.keyboard.press('j')
    await page.keyboard.press('j')
    await focusOn(page, 'empty.txt')
    await page.locator('.file.card h2', { hasText: 'empty.txt' }).waitFor({ timeout: 10_000 })
    await addressIs(page, (url) => url.hash.endsWith('&path=/empty.txt'), 'followed the preview')
    // On a folder it closes.
    for (const _ of [1, 2, 3]) await page.keyboard.press('k')
    await focusOn(page, 'Trip')
    await page.locator('.file.card').waitFor({ state: 'detached', timeout: 10_000 })
    await addressIs(page, (url) => !url.hash.includes('path='), 'closed the preview')
    // The preview was one step in the history, however far it went.
    await page.goBack()
    await addressIs(page, (url) => !url.hash.includes('path='), 'went back to before it')
    // As in Finder's column view: → (l) goes into a folder, ← (h) back out, onto the folder.
    await page.evaluate(() => (document.activeElement as HTMLElement | null)?.blur())
    await page.keyboard.press('l')
    await addressIs(page, (url) => url.hash.endsWith('&path=/Trip'), 'went into Trip')
    await focusOn(page, 'notes.txt')
    await page.keyboard.press('ArrowRight')
    await page.waitForTimeout(500)
    expect(new URL(page.url()).hash.endsWith('&path=/Trip'), 'a file is no folder to go into')
    await page.keyboard.press('h')
    await addressIs(page, (url) => !url.hash.includes('path='), 'went out')
    await focusOn(page, 'Trip')
    await page.keyboard.press('ArrowRight')
    await addressIs(page, (url) => url.hash.endsWith('&path=/Trip'), 'went into Trip again')
    await page.keyboard.press('ArrowLeft')
    await addressIs(page, (url) => !url.hash.includes('path='), 'went out again')
  })

  await check('in columns, the folders it is in are to the left, what the cursor is on to the right, and the keys go between them', async () => {
    await page.goto(link(plain.space))
    await page.getByRole('link', { name: 'Trip' }).waitFor({ timeout: 20_000 })
    await page.getByRole('button', { name: 'Columns' }).click()
    const cols = page.locator('#cols')
    await cols.waitFor({ timeout: 10_000 })
    // The cursor on Trip: what's in it, to the right.
    await page.evaluate(() => (document.activeElement as HTMLElement | null)?.blur())
    await page.keyboard.press('Home')
    await focusOn(page, 'Trip')
    await cols.locator('.listing.aside').getByRole('link', { name: 'notes.txt' }).waitFor({ timeout: 10_000 })
    // Into it: the top, Trip picked out, to the left.
    await page.keyboard.press('l')
    await addressIs(page, (url) => url.hash.endsWith('&path=/Trip'), 'went into Trip')
    await focusOn(page, 'notes.txt')
    await cols.locator('.listing.aside li.selected', { hasText: 'Trip' }).waitFor({ timeout: 10_000 })
    // On a file, its preview is the last column, and the address follows.
    await page.keyboard.press('j')
    await focusOn(page, 'packing.ts')
    await cols.locator('.file.card h2', { hasText: 'packing.ts' }).waitFor({ timeout: 10_000 })
    await page.locator('.preview.source').waitFor({ timeout: 10_000 })
    await addressIs(page, (url) => url.hash.endsWith('&path=/Trip/packing.ts'), 'followed the cursor')
    await page.screenshot({ path: join(out, 'columns.png') })
    // Out again: back on Trip, and what's in it to the right.
    await page.keyboard.press('h')
    await addressIs(page, (url) => !url.hash.includes('path='), 'went out')
    await focusOn(page, 'Trip')
    await cols.locator('.file.card').waitFor({ state: 'detached', timeout: 10_000 })
    await cols.locator('.listing.aside').getByRole('link', { name: 'packing.ts' }).waitFor({ timeout: 10_000 })
    // A click in a column to the left goes there.
    await page.goto(`${link(plain.space)}&path=/Trip/notes.txt`)
    await cols.locator('.file.card h2', { hasText: 'notes.txt' }).waitFor({ timeout: 20_000 })
    await cols.locator('.listing.aside').getByRole('link', { name: 'readme.md' }).click()
    await addressIs(page, (url) => url.hash.endsWith('&path=/readme.md'), 'went to readme.md')
    await cols.locator('.file.card h2', { hasText: 'readme.md' }).waitFor({ timeout: 10_000 })
    expect((await cols.locator('.listing.aside').count()) === 0, 'at the top, no column is to the left')
    // This browser keeps the choice.
    await page.reload()
    await cols.waitFor({ timeout: 20_000 })
    await page.getByRole('button', { name: 'List' }).click()
    await page.locator('.panes').waitFor({ timeout: 10_000 })
  })

  await check('an empty file downloads', async () => {
    const r = await get(page, await downloadUrl(page, 'empty.txt'))
    expect(r.status === 200 && r.bytes.length === 0, `status ${r.status}, ${r.bytes.length} bytes`)
  })

  await check('files still open after the browser stops its idle service worker', async () => {
    // It does that within a minute of nothing to do (sooner on a phone), and the one it starts
    // for the next file has none of the pages' ports: it asks them again.
    const url = await downloadUrl(page, 'readme.md')
    const cdp = await page.context().newCDPSession(page)
    await cdp.send('ServiceWorker.enable')
    await cdp.send('ServiceWorker.stopAllWorkers')
    await cdp.detach()
    const r = await get(page, url)
    expect(r.status === 200 && same(r.bytes, plain.files['readme.md']!), `status ${r.status}`)
  })

  await check(`a folder of ${bigCount} files lists, scrolls and searches quickly, drawing only what's in view`, async () => {
    const started = Date.now()
    await page.goto(link(big.space))
    await page.getByRole('heading', { name: 'Big folder' }).waitFor({ timeout: 60_000 })
    await page.getByRole('link', { name: 'file 0.txt' }).waitFor({ timeout: 60_000 })
    const opened = Date.now() - started
    const drawn = await page.locator('.rows li').count()
    expect(drawn < 100, `${drawn} rows drawn`)
    await page.getByRole('link', { name: 'file 0.txt' }).focus()
    await page.keyboard.press('End')
    // Numbers in names sort by value, as in Finder.
    const last = `file ${bigCount - 1}.txt`
    await focusOn(page, last)
    const typed = Date.now()
    const wanted = String(Math.floor(bigCount * 0.86))
    await page.locator('#search').fill(wanted)
    await page.locator('.rows.results').getByRole('link', { name: new RegExp(`file ${wanted}\\.txt`) }).first().waitFor({ timeout: 10_000 })
    const searched = Date.now() - typed
    console.log(`  (${bigCount} files: opened in ${opened} ms, searched in ${searched} ms)`)
    await page.screenshot({ path: join(out, 'big-folder.png') })
  })

  await check('on a phone, a file opens in place of the list, and closing it goes back to where the list was', async () => {
    const phone = await newPage({ viewport: { width: 390, height: 844 }, isMobile: true, hasTouch: true })
    try {
      await phone.goto(origin)
      await phone.waitForFunction(() => navigator.serviceWorker?.controller !== null, null, { timeout: 10_000 })
      await phone.goto(link(big.space))
      await phone.getByRole('link', { name: 'file 0.txt' }).waitFor({ timeout: 60_000 })
      await phone.locator('#rows').evaluate((rows) => (rows.scrollTop = 4000))
      const name = 'file 105.txt'
      await phone.getByRole('link', { name: new RegExp(`^${name}`) }).tap()
      await phone.locator('.file-head').getByText(name, { exact: true }).waitFor({ timeout: 20_000 })
      // Under the list, it would be out of sight.
      expect(!(await phone.locator('.listing').isVisible()), 'the list is hidden while the file is open')
      await phone.getByRole('link', { name: 'Close' }).tap()
      await phone.getByRole('link', { name: new RegExp(`^${name}`) }).waitFor({ timeout: 10_000 })
      const top = await phone.locator('#rows').evaluate((rows) => rows.scrollTop)
      expect(Math.abs(top - 4000) < 2, `the list is scrolled where it was (${top})`)
    } finally {
      await phone.close()
    }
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
    // Signing in opens at the top right, and Escape closes it.
    await page.getByRole('button', { name: 'Sign in', exact: true }).click()
    await page.getByLabel('Handle').waitFor({ timeout: 5_000 })
    expect(await page.getByLabel('Handle').evaluate((e) => e === document.activeElement), 'the handle field has the focus')
    await page.screenshot({ path: join(out, 'sign-in.png') })
    await page.keyboard.press('Escape')
    await page.getByLabel('Handle').waitFor({ state: 'detached', timeout: 5_000 })
    await page.getByRole('button', { name: 'Open' }).click()
    await page.getByRole('heading', { name: 'Tax papers' }).waitFor({ timeout: 20_000 })
    expect(page.url().includes('/open#at='), 'the address is the share\'s page')
  })

  // MARK: Signed in

  const signedIn = await newPage({ viewport: { width: 1200, height: 800 } })
  currentPage = signedIn
  signedIn.on('pageerror', (e) => console.log('  page error:', e.message))
  const openFolder = async (name: string) => {
    await signedIn.getByRole('link', { name: new RegExp(`^${name}( |$)`) }).click()
    await signedIn.getByRole('heading', { name: new RegExp(`${name}$`) }).waitFor({ timeout: 20_000 })
  }
  const home$ = async () => {
    await signedIn.getByRole('link', { name: 'My drive', exact: true }).click()
    await signedIn.getByRole('heading', { name: 'My drive' }).waitFor({ timeout: 20_000 })
  }

  /** Every kind of preview, in Media: PDF pages drawn (with their text), an image, audio, code
   * highlighted, Markdown rendered. */
  const previewsShow = async (p: Page) => {
    await downloadUrl(p, 'Annual report.pdf')
    await p.locator('pdf-view .pdf-page canvas').first().waitFor({ timeout: 20_000 })
    await p.locator('pdf-view .textLayer').first().getByText('Hello PDF, page 1').waitFor({ timeout: 20_000 })
    expect((await p.locator('pdf-view .pdf-page').count()) === 3, 'three pages')
    await p.screenshot({ path: join(out, `pdf-${p === signedIn ? 'online' : 'offline'}.png`) })
    await downloadUrl(p, 'pixel.png')
    await p.waitForFunction(() => (document.querySelector('.preview img') as HTMLImageElement | null)?.naturalWidth === 4, null, { timeout: 20_000 })
    await downloadUrl(p, 'tone.wav')
    await p.waitForFunction(
      () => {
        const audio = document.querySelector('.preview audio') as HTMLAudioElement | null
        return audio !== null && Math.abs(audio.duration - 1) < 0.05
      },
      null,
      { timeout: 20_000 },
    )
    await downloadUrl(p, 'app.ts')
    await p.locator('.preview.source .tok-k', { hasText: 'export' }).first().waitFor({ timeout: 20_000 })
    await downloadUrl(p, 'plan.md')
    await p.locator('.markdown').getByRole('heading', { name: 'Plan' }).waitFor({ timeout: 20_000 })
  }

  /** Signs in (at the top right) through the PDS's own pages (its password, then authorizing
   * this app), from `at`. */
  const signIn = async (p: Page, handle: string, at = '/') => {
    await p.goto(`${origin}${at}`)
    await p.getByRole('button', { name: 'Sign in', exact: true }).click()
    await p.getByLabel('Handle').fill(handle)
    await p.getByRole('button', { name: 'Continue' }).click()
    await p.locator('input[name=password]').waitFor({ timeout: 20_000 })
    await p.locator('input[name=password]').fill('password')
    await p.getByRole('button', { name: 'Sign in' }).click()
    await authorize(p, { sensitive: false, shot: handle === 'alice.test' ? 'consent.png' : undefined })
  }

  /** Authorizes this app on the PDS's consent screen. Only access it calls sensitive (every
   * space) asks to be trusted first: sign-in names ATDrive's spaces only, so it shouldn't. */
  const authorize = async (p: Page, { sensitive, shot }: { sensitive: boolean; shot?: string }) => {
    const button = p.getByRole('button', { name: 'Authorize' })
    await button.waitFor({ timeout: 20_000 })
    const trust = p.getByRole('checkbox', { name: /trust this app/ })
    expect((await trust.count()) === (sensitive ? 1 : 0), sensitive ? 'asks to be trusted' : 'asks for nothing sensitive')
    if (sensitive) await trust.check()
    if (shot) await p.screenshot({ path: join(out, shot), fullPage: true })
    await button.click()
  }

  await check('signing in goes through the PDS and lands on your drive, where its address said', async () => {
    await signIn(signedIn, 'alice.test', '/#/Docs')
    await signedIn.getByRole('heading', { name: /^My drive.*Docs$/ }).waitFor({ timeout: 30_000 })
    // Her avatar at the top right, from her profile on her PDS; it opens who she is, and signing out.
    await signedIn.locator('#account-button .avatar img').waitFor({ timeout: 20_000 })
    await signedIn.getByRole('button', { name: 'Account' }).click()
    const account = signedIn.getByRole('dialog', { name: 'Account' })
    await account.getByText('Alice', { exact: true }).waitFor({ timeout: 5_000 })
    expect(await account.getByText('@alice.test').isVisible(), 'the account is shown')
    await signedIn.screenshot({ path: join(out, 'account.png') })
    await signedIn.keyboard.press('Escape')
    await account.waitFor({ state: 'detached', timeout: 5_000 })
    const at = new URL(signedIn.url())
    expect(at.pathname === '/' && at.hash === '#/Docs', `back at /#/Docs (${signedIn.url()})`)
    await home$()
    await signedIn.waitForURL((url) => url.pathname === '/' && url.hash === '', { timeout: 10_000 })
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

  await check('your drive searches by name from its index, and says where each is', async () => {
    const found = signedIn.locator('.rows.results')
    // The index is written once the drive is synced: typed again until it answers.
    for (let i = 0; i < 20; i++) {
      await signedIn.locator('#search').fill('')
      await signedIn.locator('#search').fill('repo')
      try {
        await found.getByRole('link', { name: /Annual report\.pdf/ }).waitFor({ timeout: 1_000 })
        break
      } catch {
        // Not indexed yet.
      }
    }
    await found.getByRole('link', { name: /Annual report\.pdf/ }).waitFor({ timeout: 10_000 })
    expect(await found.getByText('My drive / Media').isVisible(), 'in Media')
    await addressIs(signedIn, (url) => url.hash === '#/?q=repo', 'changed')
    await signedIn.screenshot({ path: join(out, 'search-drive.png') })
    // In a folder, only what's below it, and a way to search everywhere.
    await signedIn.getByRole('button', { name: 'Clear' }).click()
    await openFolder('Docs')
    await signedIn.locator('#search').fill('notes')
    await signedIn.getByText('Nothing found').waitFor({ timeout: 10_000 })
    await signedIn.getByRole('link', { name: 'Search all of My drive' }).click()
    await found.getByRole('link', { name: /notes\.txt/ }).waitFor({ timeout: 10_000 })
    await addressIs(signedIn, (url) => url.hash === '#/?q=notes', 'changed')
    await signedIn.getByRole('button', { name: 'Clear' }).click()
  })

  await check('filters: kind, and shared with you or by you', async () => {
    const found = signedIn.locator('.rows.results')
    const names = async (want: (names: string[]) => boolean) => {
      let seen: string[] = []
      for (let i = 0; i < 40; i++) {
        seen = (await found.locator('.title').allTextContents()).sort()
        if (want(seen)) return seen
        await signedIn.waitForTimeout(100)
      }
      throw new Error(seen.join(', '))
    }
    await signedIn.locator('select.filter.kind').selectOption('image')
    await addressIs(signedIn, (url) => url.hash === '#/?kind=image', 'changed')
    await names((n) => n.join() === 'pixel.png')
    await signedIn.locator('select.filter.kind').selectOption('')
    await signedIn.locator('select.filter.shared').selectOption('with-me')
    await names((n) => ['From Bob', 'soup.txt', 'From Carol', 'secret.txt'].every((x) => n.includes(x)) && !n.includes('map.bin'))
    await signedIn.locator('select.filter.shared').selectOption('by-me')
    await names((n) => n.includes('Trip') && n.includes('map.bin') && !n.includes('soup.txt'))
    await signedIn.screenshot({ path: join(out, 'filters.png') })
    await signedIn.getByRole('button', { name: 'Clear' }).click()
    await signedIn.locator('.rows:not(.results)').waitFor({ timeout: 10_000 })
  })

  await check('every kind of preview shows: PDF, image, audio, code, Markdown', async () => {
    await openFolder('Media')
    await previewsShow(signedIn)
    await home$()
  })

  await check("a file's actions are in its menu, from ⋮ or a right click, and the keyboard works it", async () => {
    await openFolder('Media')
    const row = signedIn.locator('.rows li', { hasText: 'tone.wav' })
    await row.locator('a.row').click({ button: 'right' })
    const menu = signedIn.getByRole('menu', { name: 'Actions for tone.wav' })
    await menu.waitFor({ timeout: 5_000 })
    await menu.locator('a[download="tone.wav"]').waitFor({ timeout: 20_000 })
    const items = await menu.getByRole('menuitem').allTextContents()
    expect(items.join() === ['Preview', 'Download', 'Keep offline'].join(), `items: ${items.join(', ')}`)
    // The keyboard is in it: down to Download, then Escape gives it back to the row.
    await signedIn.waitForFunction(() => document.activeElement?.id === 'menu-item-0', null, { timeout: 5_000 })
    await signedIn.keyboard.press('ArrowDown')
    await signedIn.waitForFunction(() => document.activeElement?.id === 'menu-item-1', null, { timeout: 5_000 })
    await signedIn.keyboard.press('Escape')
    await menu.waitFor({ state: 'detached', timeout: 5_000 })
    await focusOn(signedIn, 'tone.wav')
    // ⋮ on the row; Preview opens it, and the menu goes.
    await row.getByRole('button', { name: 'Actions for tone.wav' }).click()
    await menu.getByRole('menuitem', { name: 'Preview' }).click()
    await menu.waitFor({ state: 'detached', timeout: 5_000 })
    await signedIn.locator('.preview audio').waitFor({ timeout: 20_000 })
    // A click outside closes it.
    await signedIn.locator('#menu-for-file').click()
    await menu.waitFor({ timeout: 5_000 })
    await signedIn.mouse.click(5, 5)
    await menu.waitFor({ state: 'detached', timeout: 5_000 })
    await home$()
  })

  await check("a mount that can't be read is held, with why, not shown empty", async () => {
    await openFolder('Old stuff')
    await signedIn.getByRole('alert').filter({ hasText: 'Deleted' }).waitFor({ timeout: 10_000 })
    await signedIn.screenshot({ path: join(out, 'held-mount.png') })
    await home$()
  })

  await check('a reload stays signed in, and where it was', async () => {
    await openFolder('Docs')
    await signedIn.waitForURL((url) => url.hash === '#/Docs', { timeout: 10_000 })
    await signedIn.reload()
    await signedIn.getByRole('heading', { name: /^My drive.*Docs$/ }).waitFor({ timeout: 30_000 })
    await home$()
  })

  /** A row of the list, by its name. */
  const row$ = (name: string) => signedIn.getByRole('link', { name: new RegExp(`^${name.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}( |$)`) })

  await check("the Spaces folder, switched on, shows other apps' data, everyone's, read-only", async () => {
    await signedIn.getByRole('button', { name: 'Account' }).click()
    const toggle = signedIn.getByRole('switch', { name: 'Spaces folder' })
    expect((await toggle.getAttribute('aria-checked')) === 'false', 'off to start with')
    expect(!(await row$('Spaces').isVisible()), 'no Spaces folder while off')
    expect(await signedIn.locator('#spaces-note').isVisible(), 'it says switching it on asks for more')
    // Sign-in asked for ATDrive's spaces only: switching it on asks the PDS for every space.
    await toggle.click()
    // The PDS's pages again: its password (it wasn't asked to remember her), then the consent.
    const password = signedIn.locator('input[name=password]')
    await password.or(signedIn.getByRole('button', { name: 'Authorize' })).first().waitFor({ timeout: 20_000 })
    if (await password.isVisible()) {
      await password.fill('password')
      await signedIn.getByRole('button', { name: 'Sign in' }).click()
    }
    await authorize(signedIn, { sensitive: true, shot: 'spaces-consent.png' })
    await signedIn.getByRole('heading', { name: /^My drive/ }).waitFor({ timeout: 30_000 })
    await signedIn.getByRole('button', { name: 'Account' }).click()
    await signedIn.waitForFunction(() => document.querySelector('#spaces-switch')?.getAttribute('aria-checked') === 'true', null, { timeout: 10_000 })
    expect(!(await signedIn.locator('#spaces-note').isVisible()), 'nothing more to ask for')
    await row$('Spaces').waitFor({ timeout: 30_000 })
    await signedIn.screenshot({ path: join(out, 'spaces-switch.png') })
    await signedIn.keyboard.press('Escape')
    await signedIn.screenshot({ path: join(out, 'spaces-in-drive.png') })
    await openFolder('Spaces')
    await openFolder('Bulletin')
    for (const name of ['home', '@bob.test kitchen', '@carol.test attic'])
      await row$(name).waitFor({ timeout: 10_000 })
    await signedIn.screenshot({ path: join(out, 'spaces-apps.png') })
    await openFolder('home')
    await openFolder('note')
    for (const name of ['3mnotealice22.json', '@bob.test 3mnotebob2222.json', '@bob.test 3mnotebob2222.blobs'])
      await row$(name).waitFor({ timeout: 10_000 })
    // A record is its JSON, as stored; bob's, read at his PDS with a member's credential.
    const mine = await get(signedIn, await downloadUrl(signedIn, '3mnotealice22.json'))
    const record = JSON.parse(new TextDecoder().decode(Uint8Array.from(mine.bytes)))
    expect(record.text === 'Milk' && record.$type === 'my.bulletin.note', `alice's note: ${JSON.stringify(record)}`)
    const theirs = await get(signedIn, await downloadUrl(signedIn, '@bob.test 3mnotebob2222.json'))
    expect(new TextDecoder().decode(Uint8Array.from(theirs.bytes)).includes('"Eggs"'), "bob's note")
    await signedIn.locator('.preview.source').getByText('"Eggs"').waitFor({ timeout: 10_000 })
    await signedIn.screenshot({ path: join(out, 'spaces-record.png') })
    // Dark, and on a phone.
    await signedIn.emulateMedia({ colorScheme: 'dark' })
    await signedIn.screenshot({ path: join(out, 'spaces-record-dark.png') })
    await signedIn.setViewportSize({ width: 390, height: 760 })
    await signedIn.screenshot({ path: join(out, 'spaces-phone.png') })
    await signedIn.setViewportSize({ width: 1200, height: 800 })
    await signedIn.emulateMedia({ colorScheme: 'light' })
    // Its picture, beside it: fetched from bob's PDS, checked against its CID.
    await openFolder('@bob.test 3mnotebob2222.blobs')
    const png$ = signedIn.locator('.rows a.row', { hasText: '.png' })
    const pngName = (await png$.locator('.title').textContent())!.trim()
    const blob = await get(signedIn, await downloadUrl(signedIn, pngName))
    expect(same(blob.bytes, picture), 'the picture matches')
    await signedIn.locator('.preview img').waitFor({ timeout: 10_000 })
    await signedIn.screenshot({ path: join(out, 'spaces-blob.png') })
    // Read-only, and not kept offline: its menu opens and downloads, nothing else.
    await signedIn.locator('#menu-for-file').click()
    await signedIn.getByRole('menu').locator('a[download]').waitFor({ timeout: 10_000 })
    const items = await signedIn.getByRole('menu').getByRole('menuitem').allTextContents()
    expect(items.join() === 'Download', `items: ${items.join(', ')}`)
    await signedIn.keyboard.press('Escape')
    await signedIn.locator('.path').getByRole('link', { name: 'Bulletin', exact: true }).click()
    // A space that keeps others' records from ATDrive (carol's lets only another app in) says
    // so: what's yours in it is still there.
    await openFolder('@carol.test attic')
    await signedIn.getByRole('status').filter({ hasText: 'only other apps' }).waitFor({ timeout: 10_000 })
    await openFolder('note')
    await row$('3mnoteattic23.json').waitFor({ timeout: 10_000 })
    expect(!(await row$('@carol.test 3mnoteattic22.json').isVisible()), "carol's record isn't shown")
    await signedIn.locator('.path').getByRole('link', { name: '@carol.test attic', exact: true }).click()
    await signedIn.getByRole('status').filter({ hasText: 'only other apps' }).waitFor({ timeout: 10_000 })
    await signedIn.screenshot({ path: join(out, 'spaces-refused.png') })
    await home$()
  })

  await check('switched off, the Spaces folder goes', async () => {
    await signedIn.getByRole('button', { name: 'Account' }).click()
    await signedIn.getByRole('switch', { name: 'Spaces folder' }).click()
    await signedIn.keyboard.press('Escape')
    await row$('Spaces').waitFor({ state: 'detached', timeout: 10_000 })
  })

  type Selection = { files: { name: string; contents: Uint8Array }[] } | { folder: string }
  const chooseFiles = async (p: Page, chosen: Selection) => {
    await p.locator('#upload-button').click()
    const menu = p.getByRole('menu', { name: /^Upload to / })
    await menu.waitFor({ timeout: 10_000 })
    if ('files' in chosen) {
      await menu.locator('input[type=file][multiple]').setInputFiles(
        chosen.files.map((f) => ({ name: f.name, mimeType: 'application/octet-stream', buffer: Buffer.from(f.contents) })),
      )
    } else {
      await menu.locator('input[type=file][webkitdirectory]').setInputFiles(chosen.folder)
    }
  }
  /** Uploads into the open folder and waits for every file to finish. */
  const upload = async (p: Page, chosen: Selection, count: number) => {
    const before = await p.locator('.uploads .upload-item .done').count()
    await chooseFiles(p, chosen)
    const panel = p.locator('.uploads')
    await panel.waitFor({ timeout: 10_000 })
    // The panel lists earlier uploads too, until it's closed.
    const items = panel.locator('.upload-item')
    for (const start = Date.now(); (await items.locator('.done').count()) < before + count; await p.waitForTimeout(250)) {
      if ((await items.locator('.problem').count()) > 0 || Date.now() - start > 60_000) break
    }
    const done = (await items.locator('.done').count()) - before
    expect(done === count, `${done} of ${count} uploaded: ${(await items.allTextContents()).join('; ')}`)
  }
  /** Bytes that don't repeat, `n` of them, from `seed`. */
  const noise = (n: number, seed: number) => {
    const out = new Uint8Array(n)
    let x = seed >>> 0 || 1
    for (let i = 0; i < n; i++) {
      x ^= x << 13
      x ^= x >>> 17
      x ^= x << 5
      out[i] = x & 0xff
    }
    return out
  }


  /** The node records of a space, by name. */
  const nodesByName = async (account: typeof alice, space: string, key?: Uint8Array) => {
    const out: Record<string, { rkey: string; value: any; fields: any }> = {}
    for (const [rkey, value] of Object.entries(await records(pds, account, space, 'app.atdrive.node'))) {
      const fields = value.sealed ? await unseal(key!, value.sealed, space, 'app.atdrive.node', rkey) : value
      out[fields.name] = { rkey, value, fields }
    }
    return out
  }
  const uploadedHere = {
    'hello.txt': new TextEncoder().encode('Hello from the browser.\n'),
    'video.bin': noise(2_500_000, 7),
    'todo.md': new TextEncoder().encode('# Another todo\n'),
  }

  await check('cancelling queued files and pending final blobs publishes no file records', async () => {
    const endpoint = pds.url + '/xrpc/com.atproto.repo.uploadBlob**'
    const names = ['cancel-a.bin', 'cancel-b.bin', 'cancel-c.bin']
    const panel = signedIn.locator('.uploads')
    let requests = 0
    await signedIn.route(endpoint, async (route) => {
      if (route.request().method() !== 'POST') return route.continue()
      // Keep the request pending. The browser aborts it when the user cancels.
      requests++
    })
    try {
      await chooseFiles(signedIn, { files: names.map((name, i) => ({ name, contents: noise(3, i + 1) })) })
      // Both slots are occupied by one-blob files. The third is still waiting.
      for (const start = Date.now(); requests < 2 && Date.now() - start < 10_000;) await signedIn.waitForTimeout(50)
      expect(requests === 2, 'both blob requests started')
      const waiting = panel.locator('.upload-item').filter({ hasText: 'Waiting' })
      const queued = await waiting.locator('.upload-name').textContent({ timeout: 10_000 })
      await waiting.locator('.cancel').click()
      for (const name of names) {
        if (name !== queued) await panel.getByRole('button', { name: 'Cancel ' + name, exact: true }).click()
      }
      await panel.getByText('Cancelled', { exact: true }).nth(2).waitFor({ timeout: 10_000 })
      expect(requests === 2, 'the queued file never started')
    } finally {
      await signedIn.unroute(endpoint)
    }
    const nodes = await nodesByName(alice, home.space)
    expect(names.every((name) => !nodes[name]), 'no cancelled file was published')
    await panel.getByRole('button', { name: 'Close' }).click()
  })

  await check('files chosen upload into the folder that is open, and download byte for byte', async () => {
    await openFolder('Docs')
    await upload(signedIn, { files: Object.entries(uploadedHere).map(([name, contents]) => ({ name, contents })) }, 3)
    await signedIn.screenshot({ path: join(out, 'uploaded.png') })
    // Its name taken already, the new todo.md is "todo (2).md": nothing is replaced.
    for (const [name, want] of [
      ['hello.txt', uploadedHere['hello.txt']],
      ['video.bin', uploadedHere['video.bin']],
      ['todo (2).md', uploadedHere['todo.md']],
      ['todo.md', home.files['todo.md']!],
    ] as const) {
      await row$(name).waitFor({ timeout: 30_000 })
      const r = await get(signedIn, await downloadUrl(signedIn, name))
      expect(same(r.bytes, want), `${name} matches`)
    }
    // As the other clients write them: a node in Docs naming its first version, which holds the
    // chunks, as the node does.
    const nodes = await nodesByName(alice, home.space)
    const video = nodes['video.bin']!
    expect(video.fields.parent === '3mdocs2222222' && video.fields.kind === 'file', `video.bin's node: ${JSON.stringify(video.fields)}`)
    expect(video.fields.size === 2_500_000 && video.value.chunks.length >= 2, `${video.value.chunks.length} chunks`)
    expect(video.fields.sha256 === createHash('sha256').update(uploadedHere['video.bin']).digest('hex'), 'its SHA-256')
    const versions = await records(pds, alice, home.space, 'app.atdrive.version')
    const version = versions[video.fields.version]
    expect(video.fields.contentsFrom === video.fields.version && version !== undefined, 'its version is there')
    expect(version.node === video.rkey && version.change === 'created' && typeof version.device === 'string', `its version: ${JSON.stringify(version)}`)
    expect(JSON.stringify(version.chunks) === JSON.stringify(video.value.chunks), 'the version holds the same chunks')
    await home$()
  })

  await check('a folder chosen uploads with the folders in it, and leaves clutter out', async () => {
    const folder = join(out, 'upload', 'Camera roll')
    mkdirSync(join(folder, 'Day 2'), { recursive: true })
    writeFileSync(join(folder, 'one.txt'), 'One.\n')
    writeFileSync(join(folder, 'Day 2', 'two.txt'), 'Two.\n')
    writeFileSync(join(folder, '.DS_Store'), 'clutter')
    await upload(signedIn, { folder }, 2)
    await openFolder('Camera roll')
    await row$('one.txt').waitFor({ timeout: 30_000 })
    expect(!(await row$('.DS_Store').isVisible()), 'no .DS_Store')
    await openFolder('Day 2')
    const r = await get(signedIn, await downloadUrl(signedIn, 'two.txt'))
    expect(new TextDecoder().decode(Uint8Array.from(r.bytes)) === 'Two.\n', 'two.txt matches')
    await home$()
  })

  let uploadedToTrip = false
  await check("into a share of your own it goes in the share's space; a share someone else owns has no Upload", async () => {
    await openFolder('Trip')
    await upload(signedIn, { files: [{ name: 'route.txt', contents: new TextEncoder().encode('North, then east.\n') }] }, 1)
    await row$('route.txt').waitFor({ timeout: 30_000 })
    expect('route.txt' in (await nodesByName(alice, trip.space)), "it's in the share")
    uploadedToTrip = true
    await home$()
    await openFolder('From Bob')
    expect((await signedIn.locator('#upload-button').count()) === 0, 'no Upload in a share of bob\'s')
    await home$()
  })

  await check('signing out forgets the session and everything with it', async () => {
    await signedIn.getByRole('button', { name: 'Account' }).click()
    await signedIn.getByRole('button', { name: 'Sign out' }).click()
    await signedIn.getByRole('button', { name: 'Sign in', exact: true }).waitFor({ timeout: 20_000 })
    const databases = await signedIn.evaluate(async () => (await indexedDB.databases()).map((d) => d.name))
    expect(!databases.includes('atdrive-auth'), `databases left: ${databases.join(', ')}`)
    await signedIn.reload()
    await signedIn.getByRole('button', { name: 'Sign in', exact: true }).waitFor({ timeout: 20_000 })
    expect(!(await signedIn.getByText('@alice.test').isVisible()), 'no account shown')
  })

  // MARK: Offline

  // A browser of its own (its own storage): alice signs in again, and the drive is kept here.
  const offline = await browser.newContext({ viewport: { width: 1200, height: 800 } })
  const off = await offline.newPage()
  currentPage = off
  off.on('pageerror', (e) => console.log('  page error:', e.message))
  if (process.env.E2E_DEBUG) {
    off.on('console', (m) => console.log('  console:', m.text()))
    off.on('worker', (w) => w.on('console', (m) => console.log('  worker:', m.text())))
  }
  /** How many chunks this browser has cached (OPFS `chunks/`). */
  const cachedChunks = (p: Page) =>
    p.evaluate(async () => {
      try {
        const dir = await (await navigator.storage.getDirectory()).getDirectoryHandle('chunks')
        let n = 0
        for await (const _ of (dir as unknown as { keys(): AsyncIterable<string> }).keys()) n++
        return n
      } catch {
        return 0
      }
    })
  const until = async (what: string, f: () => Promise<boolean>, timeout = 20_000) => {
    for (const start = Date.now(); Date.now() - start < timeout; await new Promise((r) => setTimeout(r, 250))) if (await f()) return
    throw new Error(`never: ${what}`)
  }
  /** The window gets focus: the page asks for a sync (which the worker skips if it synced in
   * the last 15 seconds). */
  const poke = (p: Page) => p.evaluate(() => window.dispatchEvent(new Event('focus')))
  /** Pokes until `locator` is in the state wanted: the next sync that runs brings it. */
  const syncUntil = async (p: Page, locator: ReturnType<Page['locator']>, state: 'visible' | 'detached' = 'visible') => {
    for (const start = Date.now(); Date.now() - start < 40_000; ) {
      await poke(p)
      try {
        await locator.waitFor({ state, timeout: 2_000 })
        return
      } catch {
        // Not yet.
      }
    }
    throw new Error(`never ${state}: ${locator}`)
  }
  const openIn = async (p: Page, name: string) => {
    await p.getByRole('link', { name: new RegExp(`^${name}( |$)`) }).click()
    await p.getByRole('heading', { name: new RegExp(`${name}$`) }).waitFor({ timeout: 20_000 })
  }
  const homeIn = async (p: Page) => {
    await p.getByRole('link', { name: 'My drive', exact: true }).click()
    await p.getByRole('heading', { name: 'My drive' }).waitFor({ timeout: 20_000 })
  }

  await check('signed in, the drive is synced, its records only: no file is fetched', async () => {
    // This browser's database pool was left with one file, as a worker stopped while making them
    // leaves it (its tab reloaded on its first load): the database still opens, so everything
    // offline below starts from there.
    await off.goto(`${origin}/release.json`)
    await off.evaluate(async () => {
      const root = await navigator.storage.getDirectory()
      const pool = await (await root.getDirectoryHandle('.atdrive-db', { create: true })).getDirectoryHandle('.opaque', { create: true })
      await pool.getFileHandle('left-over', { create: true })
    })
    // A signed-out worker can own SQLite, but must never adopt another
    // tab's login just because that tab needs to sync.
    const anonymous = await offline.newPage()
    await anonymous.goto(origin)
    await anonymous.getByRole('button', { name: 'Sign in', exact: true }).waitFor({ timeout: 20_000 })
    await off.goto(origin)
    await off.waitForFunction(() => navigator.serviceWorker?.controller !== null, null, { timeout: 10_000 })
    await signIn(off, 'alice.test')
    await off.getByRole('heading', { name: 'My drive' }).waitFor({ timeout: 30_000 })
    await off.getByText(/^Synced /).waitFor({ timeout: 30_000 })
    expect(await anonymous.getByRole('button', { name: 'Sign in', exact: true }).isVisible(), 'the first tab stayed signed out')
    await anonymous.close()
    await openIn(off, 'From Bob')
    await off.getByRole('link', { name: 'soup.txt' }).waitFor({ timeout: 20_000 })
    await homeIn(off)
    expect((await cachedChunks(off)) === 0, `${await cachedChunks(off)} chunks cached before any file was opened`)
    await off.screenshot({ path: join(out, 'synced.png') })
  })

  await check('a file opened is cached, chunk by chunk, and nothing else', async () => {
    const r = await get(off, await downloadUrl(off, 'notes.txt'))
    expect(same(r.bytes, home.files['notes.txt']!), 'notes.txt matches')
    await until('its chunk is cached', async () => (await cachedChunks(off)) === 1)
  })

  await check('Keep offline on a folder fetches its files, and marks them', async () => {
    await openIn(off, 'Trip')
    await keepFolder(off)
    // map.bin is two chunks, and route.txt (uploaded above) one.
    const kept = 3 + (uploadedToTrip ? 1 : 0)
    await until('map.bin is cached', async () => (await cachedChunks(off)) === kept, 30_000)
    await off.locator('li', { hasText: 'map.bin' }).getByLabel('Available offline').waitFor({ timeout: 20_000 })
    await off.screenshot({ path: join(out, 'kept-offline.png') })
    await homeIn(off)
    await off.locator('li', { hasText: 'Trip' }).getByLabel('Kept offline').waitFor({ timeout: 10_000 })
  })

  await check('offline, the drive is still there, and what was kept opens', async () => {
    await offline.setOffline(true)
    await syncUntil(off, off.getByText(/^Offline/))
    await openIn(off, 'Trip')
    const r = await get(off, await downloadUrl(off, 'map.bin'))
    expect(r.status === 200 && same(r.bytes, trip.files['map.bin']!), `map.bin from the cache (status ${r.status})`)
    await homeIn(off)
    await openIn(off, 'Docs')
    expect(await off.locator('li.unavailable', { hasText: 'todo.md' }).isVisible(), 'a file never opened is marked unavailable')
    await off.getByRole('link', { name: 'todo.md' }).click()
    await off.getByText('Not available offline').waitFor({ timeout: 10_000 })
    await off.screenshot({ path: join(out, 'offline.png') })
    await homeIn(off)
  })

  await check('back online, changes made elsewhere come in with the next sync', async () => {
    await offline.setOffline(false)
    const added = await addFile(pds, alice, home.space, { name: 'from-cli.txt', contents: new TextEncoder().encode('Hi.\n') })
    await syncUntil(off, off.getByRole('link', { name: 'from-cli.txt' }))
    await off.getByText(/^Synced /).waitFor({ timeout: 30_000 })
    await deleteNode(pds, alice, home.space, added)
    await syncUntil(off, off.getByRole('link', { name: 'from-cli.txt' }), 'detached')
  })

  await check('kept offline, every kind of preview shows with the network off, and search works', async () => {
    await openIn(off, 'Media')
    await keepFolder(off)
    await Promise.all(['Annual report.pdf', 'pixel.png', 'tone.wav', 'app.ts', 'plan.md'].map((name) =>
      off.locator('li', { hasText: name }).getByLabel('Available offline').waitFor({ timeout: 30_000 }),
    ))
    // Online once, so pdf.js itself is loaded: reloading offline needs the release cache (#105).
    await downloadUrl(off, 'Annual report.pdf')
    await off.locator('pdf-view .pdf-page canvas').first().waitFor({ timeout: 20_000 })
    await homeIn(off)
    await offline.setOffline(true)
    await syncUntil(off, off.getByText(/^Offline/))
    await openIn(off, 'Media')
    await previewsShow(off)
    await off.locator('#search').fill('tone')
    await off.locator('.rows.results').getByRole('link', { name: /tone\.wav/ }).waitFor({ timeout: 10_000 })
    await off.getByRole('button', { name: 'Clear' }).click()
  })
  // check() records a failure and continues. Restore the network even if a preview failed.
  await offline.setOffline(false)

  await check('with its servers out of reach, a new tab opens the drive from what this browser keeps', async () => {
    // Its PDS and the PLC directory refuse everything; the page itself still loads (offline,
    // the release cache serves it: #105).
    const block = (route: { abort(): Promise<void> }) => route.abort()
    await offline.route(`${pds.url}/**`, block)
    await offline.route(`${net.plc.url}/**`, block)
    const cut = await offline.newPage({ viewport: { width: 1200, height: 800 } })
    currentPage = cut
    try {
      await cut.goto(origin)
      await cut.getByRole('heading', { name: 'My drive' }).waitFor({ timeout: 30_000 })
      await cut.getByText(/^Offline/).waitFor({ timeout: 30_000 })
      await openIn(cut, 'Trip')
      const r = await get(cut, await downloadUrl(cut, 'map.bin'))
      expect(r.status === 200 && same(r.bytes, trip.files['map.bin']!), `map.bin from the cache (status ${r.status})`)
      await cut.screenshot({ path: join(out, 'unreachable.png') })
    } finally {
      await cut.close()
      await offline.unroute(`${pds.url}/**`, block)
      await offline.unroute(`${net.plc.url}/**`, block)
      currentPage = off
    }
  })

  await check('a second tab opens the drive from what the first keeps, and hears of changes', async () => {
    // Both tabs must be at the root to see second.txt, wherever the preview check left us.
    await off.goto(origin)
    await off.getByRole('link', { name: /^Trip( |$)/ }).waitFor({ timeout: 20_000 })
    const second = await offline.newPage({ viewport: { width: 1200, height: 800 } })
    currentPage = second
    if (process.env.E2E_DEBUG) second.on('worker', (w) => w.on('console', (m) => console.log('  worker 2:', m.text())))
    await second.goto(origin)
    await second.getByRole('heading', { name: 'My drive' }).waitFor({ timeout: 30_000 })
    await second.locator('li', { hasText: 'Trip' }).getByLabel('Kept offline').waitFor({ timeout: 20_000 })
    // The first tab syncs; this one asks it to, and hears what changed.
    const added = await addFile(pds, alice, home.space, { name: 'second.txt', contents: new TextEncoder().encode('Two.\n') })
    await syncUntil(second, second.getByRole('link', { name: 'second.txt' }))
    await off.getByRole('link', { name: 'second.txt' }).waitFor({ timeout: 30_000 })
    await deleteNode(pds, alice, home.space, added)
    // When the first tab closes, this one takes over syncing, even in the middle of a sync it
    // heard of (held here, so it is): that one went with the tab, and isn't waited on.
    await off.route(`${pds.url}/xrpc/com.atproto.space.listRepoOps**`, () => {})
    await poke(second)
    await second.getByText('Syncing…').waitFor({ timeout: 10_000 })
    await off.close()
    await syncUntil(second, second.getByRole('link', { name: 'second.txt' }), 'detached')
    await second.screenshot({ path: join(out, 'second-tab.png') })
  })

  await check('signing out empties the cache and closes a members-only preview in another tab', async () => {
    const second = offline.pages()[0]!
    const viewer = await offline.newPage()
    await viewer.goto(link(garden.space))
    await viewer.getByRole('heading', { name: 'Garden' }).waitFor({ timeout: 20_000 })
    const download = await downloadUrl(viewer, 'tomatoes.txt')
    const text = viewer.locator('.preview.source').getByText('Water daily.')
    await text.waitFor({ timeout: 10_000 })
    await second.getByRole('button', { name: 'Account' }).click()
    await second.getByRole('button', { name: 'Sign out' }).click()
    await second.getByRole('button', { name: 'Sign in', exact: true }).waitFor({ timeout: 20_000 })
    await until('the cache is emptied', async () => (await cachedChunks(second)) === 0)
    await viewer.getByRole('heading', { name: 'Not shared, or no longer there' }).waitFor({ timeout: 20_000 })
    expect(!(await text.isVisible()), 'the private preview was cleared')
    expect((await get(viewer, download)).status === 404, 'the old download URL was revoked')
    await viewer.close()
  })
  await offline.close()

  // MARK: A large drive (opt-in: `E2E_BIG_HOME=50000`)

  const bigHome = Number(process.env.E2E_BIG_HOME ?? 0)
  if (bigHome > 0) {
    await check(`a drive of ${bigHome} files opens, and searches by name as you type`, async () => {
      const erin = await createAccount(pds, 'erin.test')
      const words = ['report', 'photo', 'invoice', 'notes', 'draft', 'trip', 'lisbon', 'budget', 'scan', 'music']
      const folders = Array.from({ length: 50 }, (_, i) => ({
        id: `3mfolder${String.fromCharCode(97 + Math.floor(i / 26))}${String.fromCharCode(97 + (i % 26))}222`,
        name: `Folder ${i}`,
      }))
      const written = Date.now()
      await writeShare(pds, erin, {
        name: 'Erin',
        encrypted: false,
        home: true,
        folders,
        files: Array.from({ length: bigHome }, (_, i) => ({
          name: `${words[i % 10]} ${words[(i * 7) % 10]} ${i}.txt`,
          parent: folders[i % 50]!.id,
          contents: new TextEncoder().encode('same\n'),
        })),
      })
      console.log(`  (written in ${Date.now() - written} ms)`)
      const context = await browser.newContext({ viewport: { width: 1200, height: 800 } })
      // `E2E_PROFILE=1`: CPU profiles of the page and its worker, in e2e/out/big-*.cpuprofile.
      const profiler = process.env.E2E_PROFILE ? await profile(profilePort, join(out, 'big')) : undefined
      const p = await context.newPage()
      await profiler?.attachPages()
      currentPage = p
      try {
        const started = Date.now()
        await signIn(p, 'erin.test')
        // The first time, a large drive says how far reading it has got.
        await p.getByText(/^Reading your drive · [\d,]+ items · /).waitFor({ timeout: 300_000 })
        await p.screenshot({ path: join(out, 'big-drive-reading.png') })
        await p.getByRole('heading', { name: 'My drive' }).waitFor({ timeout: 300_000 })
        await p.getByRole('link', { name: /^Folder 0( |$)/ }).waitFor({ timeout: 300_000 })
        const opened = Date.now() - started
        await p.getByText(/^Synced /).waitFor({ timeout: 300_000 })
        // As it's typed: the first letter (thousands of matches, the best 5,000 asked for), then
        // more, until one file is left.
        const found = p.locator('.rows.results')
        const times: string[] = []
        for (const [typed, wanted] of [
          ['i', /invoice/],
          ['invoice', /invoice/],
          ['invoice 43', /invoice draft 4322\.txt/],
          ['invoice 4322', /invoice draft 4322\.txt/],
        ] as const) {
          const at = Date.now()
          await p.locator('#search').fill(typed)
          await found.getByRole('link', { name: wanted }).first().waitFor({ timeout: 60_000 })
          times.push(`"${typed}" ${Date.now() - at} ms`)
        }
        console.log(`  (${bigHome} files: signed in and open in ${opened} ms; ${times.join(', ')})`)
        if (profiler) console.log(`  (${await profiler.stop()} CPU profiles in e2e/out)`)
        // Opened again, from what this browser keeps: once it's kept (saved after the drive is
        // shown; a tab closed before that reads it all again next time).
        await p.waitForTimeout(10_000)
        const again = Date.now()
        await p.goto(`${origin}/`)
        await p.getByRole('link', { name: /^Folder 0( |$)/ }).waitFor({ timeout: 300_000 })
        console.log(`  opened again in ${Date.now() - again} ms`)
        await p.screenshot({ path: join(out, 'big-drive.png') })
      } finally {
        await context.close()
      }
    })
  }

  // An encrypted one (opt-in besides: `E2E_BIG_HOME_ENCRYPTED=1`): opened once this browser is
  // approved, which is when its records are read with the drive's keys.
  if (bigHome > 0 && process.env.E2E_BIG_HOME_ENCRYPTED) {
    await check(`an encrypted drive of ${bigHome} files opens`, async () => {
      const frank = await createAccount(pds, 'frank.test')
      const folders = Array.from({ length: 50 }, (_, i) => ({
        id: `3mfolder${String.fromCharCode(97 + Math.floor(i / 26))}${String.fromCharCode(97 + (i % 26))}222`,
        name: `Folder ${i}`,
      }))
      const written = Date.now()
      const drive = await writeShare(pds, frank, {
        name: 'Frank',
        encrypted: true,
        home: true,
        folders,
        files: Array.from({ length: bigHome }, (_, i) => ({ name: `file ${i}.txt`, parent: folders[i % 50]!.id, contents: new TextEncoder().encode('same\n') })),
      })
      const franks = newDevice('Laptop')
      await approve(pds, frank, drive.space, drive.key!, franks, franks)
      console.log(`  (written in ${Date.now() - written} ms)`)
      const context = await browser.newContext({ viewport: { width: 1200, height: 800 } })
      const p = await context.newPage()
      currentPage = p
      try {
        const started = Date.now()
        await signIn(p, 'frank.test')
        await p.getByRole('heading', { name: 'Your drive is encrypted' }).waitFor({ timeout: 300_000 })
        const locked = Date.now() - started
        await p.getByRole('button', { name: 'Ask to approve this browser' }).click()
        await p.getByRole('heading', { name: 'Waiting for approval' }).waitFor({ timeout: 60_000 })
        let found: [string, { publicKey: { $bytes: string } }] | undefined
        for (let i = 0; i < 100 && !found; i++) {
          found = Object.entries(await deviceRecords(pds, frank, drive.space)).find(([rkey]) => rkey !== franks.id && rkey !== 'recovery') as typeof found
          if (!found) await new Promise((r) => setTimeout(r, 200))
        }
        expect(found !== undefined, "the browser's device record appears")
        await approve(pds, frank, drive.space, drive.key!, franks, {
          id: found![0],
          name: 'Chrome',
          publicKey: new Uint8Array(Buffer.from(found![1].publicKey.$bytes, 'base64')),
        })
        await p.getByRole('button', { name: 'Codes match' }).waitFor({ timeout: 60_000 })
        const approved = Date.now()
        await p.getByRole('button', { name: 'Codes match' }).click()
        await p.getByRole('link', { name: /^Folder 0( |$)/ }).waitFor({ timeout: 300_000 })
        console.log(`  (${bigHome} encrypted files: locked screen in ${locked} ms; open ${Date.now() - approved} ms after the codes matched)`)
      } finally {
        await context.close()
      }
    })
  }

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
    await daves.getByRole('link', { name: /^Plans( |$)/ }).click()
    await daves.getByRole('heading', { name: /Plans$/ }).waitFor({ timeout: 20_000 })
    const r = await get(daves, await downloadUrl(daves, 'garden.txt'))
    expect(same(r.bytes, plans.files['garden.txt']!), 'garden.txt decrypts')
  })

  await check('on an encrypted drive, an upload is sealed, its chunks encrypted, and it decrypts', async () => {
    await daves.getByRole('link', { name: 'My drive', exact: true }).click()
    await daves.getByRole('heading', { name: 'My drive' }).waitFor({ timeout: 20_000 })
    const letter = new TextEncoder().encode('Dear Bob,\n')
    const photo = noise(1_500_000, 11)
    await upload(daves, { files: [{ name: 'letter.txt', contents: letter }, { name: 'photo.raw', contents: photo }] }, 2)
    for (const [name, want] of [['letter.txt', letter], ['photo.raw', photo]] as const) {
      await daves.getByRole('link', { name: new RegExp(`^${name.replace('.', '\\.')}( |$)`) }).waitFor({ timeout: 30_000 })
      const r = await get(daves, await downloadUrl(daves, name))
      expect(same(r.bytes, want), `${name} decrypts`)
    }
    // Sealed with the drive's key, as another client reads it; its one chunk named by the key.
    const nodes = await nodesByName(dave, daveHome.space, daveHome.key!)
    const node = nodes['letter.txt']!
    expect(node !== undefined, `letter.txt isn't among ${Object.keys(nodes).join(', ')}`)
    expect(node.value.sealed !== undefined && node.value.name === undefined, 'the node is sealed')
    expect(node.fields.chunkIDs?.length === 1, `its chunk IDs: ${JSON.stringify(node.fields.chunkIDs)}`)
    const want = await chunkID(daveHome.key!, letter)
    expect(node.fields.chunkIDs[0].replace(/=+$/, '') === want, 'its chunk ID is as FORMAT.md says')
    expect(node.value.chunks[0].size === letter.length + 16, 'its chunk is encrypted (the tag added)')
    const version = (await records(pds, dave, daveHome.space, 'app.atdrive.version'))[node.fields.version]
    const opened = await unseal(daveHome.key!, version.sealed, daveHome.space, 'app.atdrive.version', node.fields.version)
    expect(opened.node === node.rkey && opened.change === 'created', `its version: ${JSON.stringify(opened)}`)
    await daves.screenshot({ path: join(out, 'uploaded-encrypted.png') })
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
    await daves.getByRole('button', { name: 'Account' }).click()
    await daves.getByRole('button', { name: 'Sign out' }).click()
    await daves.getByRole('button', { name: 'Sign in', exact: true }).waitFor({ timeout: 20_000 })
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
      await banner.getByText('An update to ATDrive is available').waitFor({ timeout: 20_000 })
      expect(await banner.getByText(/^Version 9\.0\.0 \(you have /).isVisible(), 'the banner names the new version')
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
