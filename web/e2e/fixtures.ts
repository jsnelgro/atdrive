// Shares written the way the Swift client writes them (docs/FORMAT.md), on a PDS the test runs:
// a plain one and an encrypted one, each with its public link on. Written here, independently of
// the web client's code, so the test checks the client against the format rather than itself.

import { createHash, createHmac, randomBytes, webcrypto } from 'node:crypto'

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
export type MountSpec = { id: string; name: string; space: string; parent?: string; linkKey?: string; encrypted?: boolean }
export type FolderSpec = { name: string; parent?: string; id: string }

export type WrittenShare = {
  space: string
  linkKey?: string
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
        ...(mount.encrypted ? { encrypted: true } : {}),
      },
    })
  }
  const files: Record<string, Uint8Array> = {}
  for (const file of opts.files) {
    files[file.name] = file.contents
    const id = nextTid()
    const size = file.chunkSize ?? 1 << 20
    const blobs: unknown[] = []
    const chunkIDs: string[] = []
    for (let offset = 0; offset < file.contents.length || offset === 0; offset += size) {
      const plain = file.contents.subarray(offset, offset + size)
      const chunk = key ? await encryptChunk(key, plain) : undefined
      const upload = await fetch(`${pds.url}/xrpc/com.atproto.repo.uploadBlob`, {
        method: 'POST',
        headers: { authorization: `Bearer ${account.accessJwt}`, 'content-type': 'application/octet-stream' },
        body: chunk ? chunk.ciphertext : plain,
      })
      if (!upload.ok) throw new Error(`uploadBlob: ${upload.status} ${await upload.text()}`)
      blobs.push(((await upload.json()) as { blob: unknown }).blob)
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
  if (key) {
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
  return { space, ...(linkKey ? { linkKey: b64url(linkKey) } : {}), files }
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
