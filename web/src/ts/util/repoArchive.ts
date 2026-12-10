// A whole repo as `getRepo` sends it (a STAR archive), read and checked in one pass.
//
// The reference (`readRepoStar` in `@atproto/space`) checks a repo by folding each record into
// its set hash as the records are drained, then comparing it with the commit; the state it
// reached isn't exposed, so the client hashed every record a second time to keep it, for the
// change feed. Here the same checks are made once, as the records stream in (the archive is read
// as it downloads), and the set hash is `SetHash`, which is several times faster. The commit is
// still checked by the reference (`verifyCommit`, `RepoCommit.matches`), and record paths by its
// `parseRecordPath`. `tests/ts/repoArchive.test.ts` holds it to what the reference accepts.

import { decode } from '@atproto/lex-cbor'
import { cidForCbor, isPlainObject } from '@atproto/lex-data'
import { COMMIT_VERSION, parseRecordPath, RepoCommit, type SpaceCommit, SpaceRepoVerificationError } from '@atproto/space'
import { readStar } from '@atproto/star'
import { SetHash } from './lthash.ts'

/** What `REPO_STAR_LIMITS` allows (the reference doesn't export it). */
const LIMITS = { maxMetaLength: 64 * 1024, maxKeyLength: 4 * 1024, maxValueLength: 1024 * 1024 }
const REPO_STAR_TYPE = 'atproto-space-repo'

export type ArchivedRecord = { collection: string; rkey: string; cid: string; record: Record<string, unknown> }

export type ReadRepo = {
  commit: SpaceCommit
  records: ArchivedRecord[]
  /** The set hash of the records (`LtHash`'s 2,048-byte state). */
  state: Uint8Array
}

/** The archive's metadata as a commit, or why it isn't one (as `defs.repoStarMeta` checks it). */
function commitOf(meta: unknown): SpaceCommit {
  const m = meta as Partial<Record<keyof SpaceCommit | '$type', unknown>> | null
  const fail = (why: string) => {
    throw new SpaceRepoVerificationError(`invalid repo metadata: ${why}`)
  }
  if (!m || typeof m !== 'object') return fail('not an object')
  if (m.$type !== REPO_STAR_TYPE) return fail(`$type ${String(m.$type)}`)
  if (typeof m.ver !== 'number') return fail('no version')
  if (typeof m.repo !== 'string' || !m.repo.startsWith('did:')) return fail('repo')
  if (typeof m.space !== 'string') return fail('space')
  if (typeof m.rev !== 'string') return fail('rev')
  if (!(m.data instanceof Uint8Array)) return fail('data')
  if (m.ver !== COMMIT_VERSION) throw new SpaceRepoVerificationError(`unsupported commit version: ${m.ver}`)
  return { ver: m.ver, repo: m.repo, space: m.space, rev: m.rev, data: m.data } as SpaceCommit
}

function compareBytes(a: Uint8Array, b: Uint8Array): number {
  const n = Math.min(a.length, b.length)
  for (let i = 0; i < n; i++) if (a[i] !== b[i]) return a[i]! - b[i]!
  return a.length - b.length
}

/**
 * Reads a repo's archive from `chunks` (a response body as it arrives, or the whole of it),
 * checks its commit with `check` before reading any record (the MAC, for someone else's space),
 * and every record against the commit. Throws `SpaceRepoVerificationError` if anything doesn't
 * check out; nothing is returned unless all of it does.
 */
export async function readRepoArchive(
  chunks: Iterable<Uint8Array> | AsyncIterable<Uint8Array>,
  check: (commit: SpaceCommit) => void,
  progress?: (records: number) => void,
): Promise<ReadRepo> {
  const star = await readStar(chunks, LIMITS)
  try {
    const commit = commitOf(star.meta)
    check(commit)
    const decoder = new TextDecoder()
    const hash = new SetHash()
    const records: ArchivedRecord[] = []
    let previous: Uint8Array | undefined
    for await (const { key, value } of star.pairs) {
      const path = decoder.decode(key)
      const { collection, rkey } = parseRecordPath(path)
      if (previous !== undefined && compareBytes(key, previous) <= 0)
        throw new SpaceRepoVerificationError(`records out of order at ${path}`)
      previous = key
      let record: unknown
      try {
        record = decode(value)
      } catch (cause) {
        throw new SpaceRepoVerificationError(`invalid record cbor at ${path}`, { cause })
      }
      if (!isPlainObject(record)) throw new SpaceRepoVerificationError(`invalid record at ${path}`)
      const cid = (await cidForCbor(value)).toString()
      hash.add(`${path}/${cid}`)
      records.push({ collection, rkey, cid, record: record as Record<string, unknown> })
      progress?.(records.length)
    }
    const state = hash.state()
    if (!RepoCommit.fromState(state).matches(commit)) throw new SpaceRepoVerificationError('records do not match the commit data')
    return { commit, records, state }
  } finally {
    await star[Symbol.asyncDispose]()
  }
}

/**
 * A response's body as it arrives (`ReadableStream` isn't async-iterable in every browser), with
 * `received` told the bytes so far.
 */
export async function* bodyChunks(response: Response, received?: (bytes: number) => void): AsyncGenerator<Uint8Array> {
  if (!response.body) {
    const whole = new Uint8Array(await response.arrayBuffer())
    received?.(whole.length)
    yield whole
    return
  }
  let bytes = 0
  const reader = response.body.getReader()
  let finished = false
  try {
    for (;;) {
      const { done, value } = await reader.read()
      if (done) {
        finished = true
        return
      }
      if (value?.length) {
        bytes += value.length
        received?.(bytes)
        yield value
      }
    }
  } finally {
    // Stopped early (the archive didn't check out): the rest isn't wanted.
    if (!finished) await reader.cancel().catch(() => {})
  }
}
