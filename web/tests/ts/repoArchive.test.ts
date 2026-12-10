import { encode } from '@atproto/lex-cbor'
import { readRepoStar, RepoCommit, serializeRecord } from '@atproto/space'
import { writeStar } from '@atproto/star'
import { describe, expect, it } from 'vitest'
import { readRepoArchive } from '../../src/ts/util/repoArchive.ts'

const repo = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa'
const space = 'at:space/did:plc:aaaaaaaaaaaaaaaaaaaaaaaa/app.atdrive.drive/self'
const rev = '3mabcdefghijk'

type Rec = { collection: string; rkey: string; bytes: Uint8Array; cid: { toString(): string } }

async function records(n: number): Promise<Rec[]> {
  const out: Rec[] = []
  for (let i = 0; i < n; i++)
    out.push(await serializeRecord('app.atdrive.node' as never, `3mfile${String(i).padStart(6, '0')}` as never, { name: `file ${i}.txt`, size: i } as never))
  return out
}

async function archive(recs: Rec[], commitOf: Rec[] = recs, meta: Record<string, unknown> = {}): Promise<Uint8Array[]> {
  // As `writeRepoStar` writes it, but without its checks, so a bad one can be made.
  const commit = { $type: 'atproto-space-repo', ...RepoCommit.fromRecords(commitOf as never).toCommit({ repo, space, rev } as never), ...meta }
  async function* pairs() {
    for (const r of recs) yield { key: new TextEncoder().encode(`${r.collection}/${r.rkey}`), value: r.bytes }
  }
  const chunks: Uint8Array[] = []
  for await (const c of writeStar(commit as never, pairs())) chunks.push(c)
  // Split oddly, as a response body arrives.
  const all = new Uint8Array(chunks.reduce((n, c) => n + c.length, 0))
  let at = 0
  for (const c of chunks) all.set(c, (at += c.length) - c.length)
  const split: Uint8Array[] = []
  for (let i = 0; i < all.length; i += 777) split.push(all.subarray(i, i + 777))
  return split
}

/** What the reference makes of it: its records and the state, or the error's message. */
async function reference(chunks: Uint8Array[]) {
  try {
    const read = await readRepoStar(chunks)
    const all = []
    for await (const r of read.records) all.push(r)
    return { ok: true as const, records: all.map((r) => ({ collection: r.collection, rkey: r.rkey, cid: r.cid.toString() })), state: RepoCommit.fromRecords(all).setHash.state() }
  } catch (e) {
    return { ok: false as const, message: (e as Error).message }
  }
}

async function ours(chunks: Uint8Array[]) {
  try {
    const read = await readRepoArchive(chunks, () => {})
    return { ok: true as const, records: read.records.map((r) => ({ collection: r.collection, rkey: r.rkey, cid: r.cid })), state: read.state }
  } catch (e) {
    return { ok: false as const, message: (e as Error).message }
  }
}

describe('readRepoArchive', () => {
  it('reads what the reference reads, with the same set hash', async () => {
    const recs = await records(300)
    const chunks = await archive(recs)
    const r = await reference(chunks)
    const o = await ours(chunks)
    expect(r.ok && o.ok).toBe(true)
    expect(o).toEqual(r)
  })

  it('reads an empty repo', async () => {
    const o = await ours(await archive([]))
    expect(o).toEqual(await reference(await archive([])))
  })

  it('refuses what the reference refuses', async () => {
    const recs = await records(20)
    const cases: [string, Uint8Array[]][] = [
      ['a record missing', await archive(recs.slice(1), recs)],
      ['a record too many', await archive(recs, recs.slice(1))],
      ['a record changed', await archive([{ ...recs[0]!, bytes: encode({ name: 'changed' }) }, ...recs.slice(1)], recs)],
      ['out of order', await archive([recs[1]!, recs[0]!, ...recs.slice(2)])],
      ['another version', await archive(recs, recs, { ver: 2 })],
      ['another type', await archive(recs, recs, { $type: 'atproto-space-meta' })],
      ['a bad path', await archive([{ ...recs[0]!, collection: 'not an nsid' }, ...recs.slice(1)])],
      ['not a map', await archive([{ ...recs[0]!, bytes: encode([1, 2]) }, ...recs.slice(1)])],
    ]
    for (const [name, chunks] of cases) {
      const r = await reference(chunks)
      const o = await ours(chunks)
      expect(r.ok, `${name}: the reference refuses it`).toBe(false)
      expect(o.ok, `${name}: refused here too`).toBe(false)
    }
    // Cut short.
    const whole = await archive(recs)
    expect((await ours(whole.slice(0, whole.length - 2))).ok).toBe(false)
  })

  it('checks the commit before reading any record', async () => {
    await expect(readRepoArchive(await archive(await records(3)), () => {
      throw new Error('not this repo')
    })).rejects.toThrow('not this repo')
  })
})
