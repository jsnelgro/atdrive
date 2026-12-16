// Shares written the way the Swift client writes them (docs/FORMAT.md), on a PDS the test runs:
// a plain one and an encrypted one, each with its public link on. Written here, independently of
// the web client's code, so the test checks the client against the format rather than itself.

import {
  createHash,
  createHmac,
  createPublicKey,
  diffieHellman,
  generateKeyPairSync,
  type KeyObject,
  randomBytes,
  webcrypto,
} from 'node:crypto'

const subtle = webcrypto.subtle

type Pds = { url: string }
export type Account = { did: string; handle: string; accessJwt: string }

async function call(pds: Pds, method: string, body: unknown, jwt?: string): Promise<any> {
  const response = await fetch(`${pds.url}/xrpc/${method}`, {
    method: 'POST',
    headers: { 'content-type': 'application/json', ...(jwt ? { authorization: `Bearer ${jwt}` } : {}) },
    body: JSON.stringify(body),
  })
  const text = await response.text()
  if (!response.ok) throw new Error(`${method}: ${response.status} ${text}`)
  return text ? JSON.parse(text) : {}
}

export async function createAccount(pds: Pds, handle: string): Promise<Account> {
  return call(pds, 'com.atproto.server.createAccount', { handle, email: `${handle}@example.com`, password: 'password' })
}

/** Gives an account a profile (`app.bsky.actor.profile`, as Bluesky writes it): a display name,
 * and an avatar uploaded as a blob. */
export async function setProfile(pds: Pds, account: Account, profile: { displayName: string; avatar: Uint8Array; type: string }) {
  const upload = await fetch(`${pds.url}/xrpc/com.atproto.repo.uploadBlob`, {
    method: 'POST',
    headers: { authorization: `Bearer ${account.accessJwt}`, 'content-type': profile.type },
    body: profile.avatar,
  })
  if (!upload.ok) throw new Error(`uploadBlob: ${upload.status} ${await upload.text()}`)
  const blob = ((await upload.json()) as { blob: unknown }).blob
  await call(
    pds,
    'com.atproto.repo.putRecord',
    {
      repo: account.did,
      collection: 'app.bsky.actor.profile',
      rkey: 'self',
      record: { $type: 'app.bsky.actor.profile', displayName: profile.displayName, avatar: blob },
    },
    account.accessJwt,
  )
}

const b64 = (bytes: Uint8Array) => Buffer.from(bytes).toString('base64').replace(/=+$/, '')
const b64url = (bytes: Uint8Array) => b64(bytes).replace(/\+/g, '-').replace(/\//g, '_')
const bytes$ = (bytes: Uint8Array) => ({ $bytes: b64(bytes) })
const sha256hex = (bytes: Uint8Array) => createHash('sha256').update(bytes).digest('hex')

function hkdf(ikm: Uint8Array, info: string, length = 32): Uint8Array {
  // HKDF-SHA256 with no salt (RFC 5869: a zero salt of hash length).
  const prk = createHmac('sha256', Buffer.alloc(32)).update(ikm).digest()
  const out: Buffer[] = []
  let previous = Buffer.alloc(0)
  for (let i = 1; Buffer.concat(out).length < length; i++) {
    previous = createHmac('sha256', prk).update(Buffer.concat([previous, Buffer.from(info), Buffer.from([i])])).digest()
    out.push(previous)
  }
  return new Uint8Array(Buffer.concat(out).subarray(0, length))
}

async function aesGcm(key: Uint8Array, plaintext: Uint8Array, nonce: Uint8Array, aad?: Uint8Array) {
  const k = await subtle.importKey('raw', key, 'AES-GCM', false, ['encrypt'])
  const ct = new Uint8Array(await subtle.encrypt({ name: 'AES-GCM', iv: nonce, ...(aad ? { additionalData: aad } : {}) }, k, plaintext))
  return ct
}

/** One drive key: its ID and the subkeys a share needs. */
function driveKey(raw: Uint8Array) {
  return {
    raw,
    id: Buffer.from(hkdf(raw, 'atdrive key id v1', 8)).toString('hex'),
    sealing: hkdf(raw, 'atdrive record sealing v1'),
    chunkID: hkdf(raw, 'atdrive chunk id v1'),
  }
}
type DriveKey = ReturnType<typeof driveKey>

async function seal(key: DriveKey, payload: unknown, space: string, collection: string, rkey: string) {
  const aad = Buffer.from(['atdrive record v2', space, collection, rkey].map((p) => p + '\0').join(''))
  const nonce = randomBytes(12)
  // The Swift client's encoder sorts keys; any JSON reads the same.
  const ct = await aesGcm(key.sealing, Buffer.from(JSON.stringify(payload)), nonce, aad)
  return { keyID: key.id, sealed: bytes$(Buffer.concat([nonce, ct])) }
}

async function encryptChunk(key: DriveKey, plaintext: Uint8Array) {
  const id = createHmac('sha256', key.chunkID).update(plaintext).digest()
  const ciphertext = await aesGcm(hkdf(id, 'atdrive chunk key v1'), plaintext, new Uint8Array(12))
  return { id: new Uint8Array(id), ciphertext }
}

export type FileSpec = { name: string; parent?: string; contents: Uint8Array; chunkSize?: number; continued?: boolean }
/** A mount: a node that puts another space in the drive, as a folder. */
export type MountSpec = {
  id: string
  name: string
  space: string
  parent?: string
  linkKey?: string
  /** Raw keys, oldest first: one of the owner's own encrypted shares, in an encrypted drive. */
  keyring?: Uint8Array
  encrypted?: boolean
}
export type FolderSpec = { name: string; parent?: string; id: string }

export type WrittenShare = {
  space: string
  linkKey?: string
  /** An encrypted drive's key (raw). */
  key?: Uint8Array
  files: Record<string, Uint8Array>
}

let tid = 0
const nextTid = () => `3m${(1000000000000 + tid++).toString(32).padStart(11, '2')}`.slice(0, 13)

/**
 * A drive in a space of type app.atdrive.drive: its settings, folders, files (chunked, and
 * encrypted if `encrypted`), mounts, and its link record if encrypted. By default a share with
 * its link on (a memberspace with `publicRead`); `home` makes it the account's home drive (the
 * personal space `default`); `members` lists who may read a share that isn't public.
 */
export async function writeShare(
  pds: Pds,
  account: Account,
  opts: {
    name: string
    encrypted: boolean
    folders: FolderSpec[]
    files: FileSpec[]
    mounts?: MountSpec[]
    strayRecord?: boolean
    file?: boolean
    home?: boolean
    members?: string[]
  },
): Promise<WrittenShare> {
  const skey = opts.home ? 'default' : b64url(randomBytes(16)).toLowerCase().replace(/[^a-z0-9]/g, 'x').slice(0, 26)
  const policy = opts.home
    ? { $type: 'com.atproto.personalspace.policy' }
    : { $type: 'com.atproto.memberspace.policy', publicRead: !opts.members }
  await call(pds, 'com.atproto.space.createSpace', { spaceType: 'app.atdrive.drive', skey, policy }, account.accessJwt)
  if (opts.members) {
    await call(
      pds,
      'com.atproto.memberspace.putMembers',
      {
        space: `at:space/${account.did}/app.atdrive.drive/${skey}`,
        members: opts.members.map((did) => ({ did, read: true, write: false })),
      },
      account.accessJwt,
    )
  }
  const space = `at://${account.did}/space/app.atdrive.drive/${skey}`
  const wire = `at:space/${account.did}/app.atdrive.drive/${skey}`
  const key = opts.encrypted ? driveKey(randomBytes(32)) : undefined
  const writes: { collection: string; rkey: string; value: unknown }[] = []
  const store = async (collection: string, rkey: string, payload: Record<string, unknown>, chunks?: unknown[]) => {
    const value = key
      ? { $type: collection, ...(chunks ? { chunks } : {}), sealed: await seal(key, payload, space, collection, rkey) }
      : { $type: collection, ...payload, ...(chunks ? { chunks } : {}) }
    writes.push({ collection, rkey, value })
  }
  const now = new Date().toISOString()

  await store('app.atdrive.settings', 'self', { generation: 1, retentionDays: 30, driveID: b64url(randomBytes(16)), name: opts.name, ...(opts.file ? { file: true } : {}) })
  for (const folder of opts.folders) {
    await store('app.atdrive.node', folder.id, { name: folder.name, kind: 'folder', createdAt: now, ...(folder.parent ? { parent: folder.parent } : {}) })
  }
  for (const mount of opts.mounts ?? []) {
    await store('app.atdrive.node', mount.id, {
      name: mount.name,
      kind: 'mount',
      createdAt: now,
      ...(mount.parent ? { parent: mount.parent } : {}),
      mount: {
        space: mount.space,
        ...(mount.linkKey ? { linkKey: { $bytes: mount.linkKey.replace(/-/g, '+').replace(/_/g, '/') } } : {}),
        ...(mount.keyring ? { keyring: [bytes$(mount.keyring)] } : {}),
        ...(mount.encrypted ? { encrypted: true } : {}),
      },
    })
  }
  const files: Record<string, Uint8Array> = {}
  const uploaded = new Map<string, unknown>()
  for (const file of opts.files) {
    files[file.name] = file.contents
    const id = nextTid()
    const size = file.chunkSize ?? 1 << 20
    const blobs: unknown[] = []
    const chunkIDs: string[] = []
    for (let offset = 0; offset < file.contents.length || offset === 0; offset += size) {
      const plain = file.contents.subarray(offset, offset + size)
      const chunk = key ? await encryptChunk(key, plain) : undefined
      // A plain chunk already uploaded (many files the same) is referred to again, as the
      // clients do.
      const known = chunk ? undefined : uploaded.get(sha256hex(plain))
      if (known) {
        blobs.push(known)
        if (file.contents.length === 0) break
        continue
      }
      const upload = await fetch(`${pds.url}/xrpc/com.atproto.repo.uploadBlob`, {
        method: 'POST',
        headers: { authorization: `Bearer ${account.accessJwt}`, 'content-type': 'application/octet-stream' },
        body: chunk ? chunk.ciphertext : plain,
      })
      if (!upload.ok) throw new Error(`uploadBlob: ${upload.status} ${await upload.text()}`)
      const blob = ((await upload.json()) as { blob: unknown }).blob
      blobs.push(blob)
      if (!chunk) uploaded.set(sha256hex(plain), blob)
      if (chunk) chunkIDs.push(b64(chunk.id))
      if (file.contents.length === 0) break
    }
    const payload = {
      name: file.name,
      kind: 'file',
      size: file.contents.length,
      sha256: sha256hex(file.contents),
      createdAt: now,
      modifiedAt: now,
      ...(file.parent ? { parent: file.parent } : {}),
      ...(key ? { chunkKey: key.id } : {}),
    }
    if (file.continued) {
      // The chunk list in `chunks` records, one chunk each: `<holder>-1`, `<holder>-2`, …
      const holder = nextTid()
      for (let i = 0; i < blobs.length; i++) {
        await store('app.atdrive.chunks', `${holder}-${i + 1}`, key ? { chunkIDs: [chunkIDs[i]] } : {}, [blobs[i]])
      }
      await store('app.atdrive.node', id, { ...payload, contentsFrom: holder, continuations: blobs.length })
    } else {
      await store('app.atdrive.node', id, { ...payload, ...(key ? { chunkIDs } : {}) }, blobs)
    }
  }
  if (opts.strayRecord && key) {
    // A node sealed with a key the share doesn't have: shown as unreadable, never dropped.
    const other = driveKey(randomBytes(32))
    writes.push({
      collection: 'app.atdrive.node',
      rkey: nextTid(),
      value: { $type: 'app.atdrive.node', sealed: await seal(other, { name: 'secret', kind: 'file' }, space, 'app.atdrive.node', 'x') },
    })
  }
  let linkKey: Uint8Array | undefined
  if (key && !opts.home) {
    linkKey = randomBytes(32)
    const info = Buffer.concat([Buffer.from('atdrive keyring v2\0'), Buffer.from(space), Buffer.from([0])])
    const nonce = randomBytes(12)
    const ct = await aesGcm(hkdf(linkKey, 'atdrive link key v1'), key.raw, nonce, info)
    writes.push({ collection: 'app.atdrive.link', rkey: 'self', value: { $type: 'app.atdrive.link', keyring: bytes$(Buffer.concat([nonce, ct])) } })
  }
  for (let i = 0; i < writes.length; i += 100) {
    await call(
      pds,
      'com.atproto.space.applyWrites',
      {
        space: wire,
        repo: account.did,
        validate: false,
        writes: writes.slice(i, i + 100).map((w) => ({ $type: 'com.atproto.space.applyWrites#create', ...w })),
      },
      account.accessJwt,
    )
  }
  return { space, ...(linkKey ? { linkKey: b64url(linkKey) } : {}), ...(key ? { key: key.raw } : {}), files }
}

/**
 * Adds a file to a plain drive (one chunk) as the CLI's `put` does: its blob uploaded, then its
 * node written. Returns the node's record key.
 */
export async function addFile(pds: Pds, account: Account, space: string, file: { name: string; contents: Uint8Array; parent?: string }) {
  const upload = await fetch(`${pds.url}/xrpc/com.atproto.repo.uploadBlob`, {
    method: 'POST',
    headers: { authorization: `Bearer ${account.accessJwt}`, 'content-type': 'application/octet-stream' },
    body: file.contents,
  })
  if (!upload.ok) throw new Error(`uploadBlob: ${upload.status} ${await upload.text()}`)
  const blob = ((await upload.json()) as { blob: unknown }).blob
  const rkey = nextTid()
  const now = new Date().toISOString()
  await call(
    pds,
    'com.atproto.space.applyWrites',
    {
      space: space.replace(/^at:\/\/([^/]+)\/space\//, 'at:space/$1/'),
      repo: account.did,
      validate: false,
      writes: [
        {
          $type: 'com.atproto.space.applyWrites#create',
          collection: 'app.atdrive.node',
          rkey,
          value: {
            $type: 'app.atdrive.node',
            name: file.name,
            kind: 'file',
            size: file.contents.length,
            sha256: sha256hex(file.contents),
            createdAt: now,
            modifiedAt: now,
            ...(file.parent ? { parent: file.parent } : {}),
            chunks: [blob],
          },
        },
      ],
    },
    account.accessJwt,
  )
  return rkey
}

/** Deletes a node from a drive, as the CLI's `rm` does (no trash here). */
export async function deleteNode(pds: Pds, account: Account, space: string, rkey: string) {
  await call(
    pds,
    'com.atproto.space.applyWrites',
    {
      space: space.replace(/^at:\/\/([^/]+)\/space\//, 'at:space/$1/'),
      repo: account.did,
      validate: false,
      writes: [{ $type: 'com.atproto.space.applyWrites#delete', collection: 'app.atdrive.node', rkey }],
    },
    account.accessJwt,
  )
}

// MARK: Devices of an encrypted drive

const concat = (...parts: Uint8Array[]) => new Uint8Array(Buffer.concat(parts))
const keyringInfo = (space: string) => Buffer.concat([Buffer.from('atdrive keyring v2\0'), Buffer.from(space), Buffer.from([0])])

/** HPKE (RFC 9180) in auth mode, DHKEM(X25519, HKDF-SHA256), HKDF-SHA256, AES-256-GCM, written
 * here with node:crypto: what a device wraps the drive's keyring for another with. */
async function hpkeSealAuth(sender: Device, recipient: Uint8Array, plaintext: Uint8Array, info: Uint8Array) {
  const u16 = (n: number) => Buffer.from([n >> 8, n & 0xff])
  const kem = Buffer.concat([Buffer.from('KEM'), u16(0x20)])
  const hpke = Buffer.concat([Buffer.from('HPKE'), u16(0x20), u16(1), u16(2)])
  const hmac = (key: Uint8Array, data: Uint8Array) => new Uint8Array(createHmac('sha256', key).update(data).digest())
  const extract = (suite: Buffer, salt: Uint8Array, label: string, ikm: Uint8Array) =>
    hmac(salt, concat(Buffer.from('HPKE-v1'), suite, Buffer.from(label), ikm))
  const expand = (suite: Buffer, prk: Uint8Array, label: string, info: Uint8Array, length: number) => {
    const labeled = concat(u16(length), Buffer.from('HPKE-v1'), suite, Buffer.from(label), info)
    let out = new Uint8Array(0)
    let t = new Uint8Array(0)
    for (let i = 1; out.length < length; i++) out = concat(out, (t = hmac(prk, concat(t, labeled, Buffer.from([i])))))
    return out.subarray(0, length)
  }
  const ephemeral = generateKeyPairSync('x25519')
  const enc = rawPublic(ephemeral.publicKey)
  const dh = concat(
    diffieHellman({ privateKey: ephemeral.privateKey, publicKey: x25519Public(recipient) }),
    diffieHellman({ privateKey: sender.privateKey, publicKey: x25519Public(recipient) }),
  )
  const empty = new Uint8Array(0)
  const shared = expand(kem, extract(kem, empty, 'eae_prk', dh), 'shared_secret', concat(enc, recipient, sender.publicKey), 32)
  const context = concat(Buffer.from([2]), extract(hpke, empty, 'psk_id_hash', empty), extract(hpke, empty, 'info_hash', info))
  const secret = extract(hpke, shared, 'secret', empty)
  const ciphertext = await aesGcm(expand(hpke, secret, 'key', context, 32), plaintext, expand(hpke, secret, 'base_nonce', context, 12))
  return { sender: bytes$(sender.publicKey), encapsulatedKey: bytes$(enc), ciphertext: bytes$(ciphertext) }
}

const rawPublic = (key: KeyObject) => new Uint8Array(key.export({ format: 'der', type: 'spki' }).subarray(-32))
const x25519Public = (raw: Uint8Array) =>
  createPublicKey({ key: Buffer.concat([Buffer.from('302a300506032b656e032100', 'hex'), raw]), format: 'der', type: 'spki' })

/** A device: its ID (its record's key), name and X25519 key pair. */
export type Device = { id: string; name: string; privateKey: KeyObject; publicKey: Uint8Array }

export function newDevice(name: string): Device {
  const pair = generateKeyPairSync('x25519')
  return { id: nextTid(), name, privateKey: pair.privateKey, publicKey: rawPublic(pair.publicKey) }
}

async function get(pds: Pds, method: string, params: Record<string, string>, jwt: string): Promise<any> {
  const response = await fetch(`${pds.url}/xrpc/${method}?${new URLSearchParams(params)}`, { headers: { authorization: `Bearer ${jwt}` } })
  if (!response.ok) throw new Error(`${method}: ${response.status} ${await response.text()}`)
  return response.json()
}

const wireOf = (space: string) => space.replace(/^at:\/\/([^/]+)\/space\//, 'at:space/$1/')

/** The device records in `account`'s drive at `space`, by record key. */
export async function deviceRecords(pds: Pds, account: Account, space: string): Promise<Record<string, any>> {
  return records(pds, account, space, 'app.atdrive.device')
}

/** A collection's records in a space, by record key (the first 100). */
export async function records(pds: Pds, account: Account, space: string, collection: string): Promise<Record<string, any>> {
  const out: Record<string, any> = {}
  const listed = await get(pds, 'com.atproto.space.listRecords', { space: wireOf(space), repo: account.did, collection, limit: '100' }, account.accessJwt)
  for (const r of listed.records) out[r.rkey] = r.value
  return out
}

/** An encrypted drive's chunk ID for `plaintext` (base64), as docs/FORMAT.md says. */
export async function chunkID(key: Uint8Array, plaintext: Uint8Array) {
  return b64((await encryptChunk(driveKey(key), plaintext)).id)
}

/**
 * Approves `member` (a device's ID, name and public key) as `sender` does (`Drive.approve`):
 * its record with the drive's keyring wrapped for it, and its membership sealed with the current
 * key. `sender` the member itself: a device that created the drive, or enrolled.
 */
export async function approve(
  pds: Pds,
  account: Account,
  space: string,
  keyring: Uint8Array,
  sender: Device,
  member: { id: string; name: string; publicKey: Uint8Array },
  opts: { sealWith?: Uint8Array } = {},
) {
  const current = driveKey(opts.sealWith ?? keyring.subarray(keyring.length - 32))
  const record = {
    $type: 'app.atdrive.device',
    publicKey: bytes$(member.publicKey),
    keyring: await hpkeSealAuth(sender, member.publicKey, keyring, keyringInfo(space)),
    member: await seal(current, { id: member.id, name: member.name, publicKey: bytes$(member.publicKey) }, space, 'app.atdrive.device', member.id),
    ...(member.id !== sender.id ? { approvedBy: sender.id } : {}),
    createdAt: new Date().toISOString(),
  }
  await call(
    pds,
    'com.atproto.space.putRecord',
    { space: wireOf(space), repo: account.did, collection: 'app.atdrive.device', rkey: member.id, record, validate: false },
    account.accessJwt,
  )
}

/** The drive's recovery record (the keyring under the recovery key); the key as it's shown. */
export async function writeRecovery(pds: Pds, account: Account, space: string, keyring: Uint8Array): Promise<string> {
  const recoveryKey = randomBytes(32)
  const nonce = randomBytes(12)
  const ct = await aesGcm(hkdf(recoveryKey, 'atdrive recovery wrap v1'), keyring, nonce, keyringInfo(space))
  await call(
    pds,
    'com.atproto.space.putRecord',
    {
      space: wireOf(space),
      repo: account.did,
      collection: 'app.atdrive.device',
      rkey: 'recovery',
      record: { $type: 'app.atdrive.device', recoveryKeyring: { sealed: bytes$(Buffer.concat([nonce, ct])) } },
      validate: false,
    },
    account.accessJwt,
  )
  // 32 bytes and a 3-byte checksum, in Crockford base32, in groups of 4.
  const checksum = createHash('sha256').update('atdrive recovery key checksum v1').update(recoveryKey).digest().subarray(0, 3)
  const alphabet = '0123456789ABCDEFGHJKMNPQRSTVWXYZ'
  let bits = ''
  for (const b of Buffer.concat([recoveryKey, checksum])) bits += b.toString(2).padStart(8, '0')
  const text = bits.match(/.{5}/g)!.map((five) => alphabet[parseInt(five, 2)]).join('')
  return text.match(/.{4}/g)!.join('-')
}

/** A pairing code (docs/FORMAT.md): 20 digits from SHA-256 of the label, strings and keys. */
export function pairingCode(label: string, space: string, keys: Uint8Array[]): string {
  const digest = createHash('sha256').update(`${label}\0${space}\0`).update(Buffer.concat(keys)).digest()
  let text = ''
  for (let i = 0; i < 2; i++) text += (digest.readBigUInt64BE(i * 8) % 10_000_000_000n).toString().padStart(10, '0')
  return text.match(/.{5}/g)!.join(' ')
}

/** Opens a value sealed with `key` (raw) for a record: what another device reads. */
export async function unseal(key: Uint8Array, sealed: { keyID: string; sealed: { $bytes: string } }, space: string, collection: string, rkey: string) {
  const k = driveKey(key)
  if (sealed.keyID !== k.id) throw new Error('sealed with another key')
  const box = Buffer.from(sealed.sealed.$bytes, 'base64')
  const aes = await subtle.importKey('raw', k.sealing, 'AES-GCM', false, ['decrypt'])
  const aad = Buffer.from(['atdrive record v2', space, collection, rkey].map((p) => p + '\0').join(''))
  const plain = await subtle.decrypt({ name: 'AES-GCM', iv: box.subarray(0, 12), additionalData: aad }, aes, box.subarray(12))
  return JSON.parse(Buffer.from(plain).toString('utf8'))
}

/** The account's inbox: a memberspace nobody is a member of, which anyone may write to. */
export async function createInbox(pds: Pds, account: Account) {
  await call(
    pds,
    'com.atproto.space.createSpace',
    {
      spaceType: 'app.atdrive.inbox',
      skey: 'self',
      policy: { $type: 'com.atproto.memberspace.policy', publicRead: false, publicWrite: true },
    },
    account.accessJwt,
  )
}

/** An invite from `from` to `to`, naming `space`, in `from`'s repo in `to`'s inbox. */
export async function invite(pds: Pds, from: Account, to: string, space: string) {
  const skey = space.split('/').pop()!
  await call(
    pds,
    'com.atproto.space.createRecord',
    {
      space: `at:space/${to}/app.atdrive.inbox/self`,
      repo: from.did,
      collection: 'app.atdrive.invite',
      rkey: skey,
      record: { $type: 'app.atdrive.invite', space, createdAt: new Date().toISOString() },
      validate: false,
    },
    from.accessJwt,
  )
}

// MARK: Other apps' spaces (the Spaces folder)

/** Another app's space: a memberspace of `type`, its members allowed to write (`allowedApps`:
 * only those apps may read it). Returns its at:// address. */
export async function createAppSpace(
  pds: Pds,
  owner: Account,
  opts: { type: string; key: string; members: string[]; allowedApps?: string[] },
): Promise<string> {
  await call(
    pds,
    'com.atproto.space.createSpace',
    {
      spaceType: opts.type,
      skey: opts.key,
      policy: {
        $type: 'com.atproto.memberspace.policy',
        publicRead: false,
        publicWrite: false,
        ...(opts.allowedApps ? { allowedApps: opts.allowedApps } : {}),
      },
    },
    owner.accessJwt,
  )
  const wire = `at:space/${owner.did}/${opts.type}/${opts.key}`
  if (opts.members.length)
    await call(
      pds,
      'com.atproto.memberspace.putMembers',
      { space: wire, members: opts.members.map((did) => ({ did, read: true, write: true })) },
      owner.accessJwt,
    )
  return `at://${owner.did}/space/${opts.type}/${opts.key}`
}

/** Uploads a blob, as an app would before referring to it in a record. */
export async function uploadBlob(pds: Pds, account: Account, bytes: Uint8Array, type: string): Promise<unknown> {
  const upload = await fetch(`${pds.url}/xrpc/com.atproto.repo.uploadBlob`, {
    method: 'POST',
    headers: { authorization: `Bearer ${account.accessJwt}`, 'content-type': type },
    body: bytes,
  })
  if (!upload.ok) throw new Error(`uploadBlob: ${upload.status} ${await upload.text()}`)
  return ((await upload.json()) as { blob: unknown }).blob
}

/** A record of another app's, in `writer`'s repo in a space. */
export async function writeAppRecord(pds: Pds, writer: Account, space: string, record: { collection: string; rkey: string; value: Record<string, unknown> }) {
  await call(
    pds,
    'com.atproto.space.createRecord',
    {
      space: space.replace(/^at:\/\/([^/]+)\/space\//, 'at:space/$1/'),
      repo: writer.did,
      collection: record.collection,
      rkey: record.rkey,
      record: { $type: record.collection, ...record.value },
      validate: false,
    },
    writer.accessJwt,
  )
}

/** Publishes the lexicons in `dir` as `com.atproto.lexicon.schema` records in `account`'s repo, as
 * `atdrive dev lexicons publish` does (docs/LEXICONS.md). */
export async function publishLexicons(pds: Pds, account: Account, schemas: Record<string, unknown>[]) {
  for (const schema of schemas)
    await call(
      pds,
      'com.atproto.repo.putRecord',
      {
        repo: account.did,
        collection: 'com.atproto.lexicon.schema',
        rkey: schema.id,
        record: { ...schema, $type: 'com.atproto.lexicon.schema' },
        validate: false,
      },
      account.accessJwt,
    )
}
