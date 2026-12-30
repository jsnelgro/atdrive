// The chunker against the fixed vectors `ChunkerTests` checks in the Swift client (computed
// independently by Tests/vectors/chunker_vectors.py), so both clients cut files the same way and
// chunks dedupe across them.

import { createHash } from 'node:crypto'
import { describe, expect, it } from 'vitest'
import { Chunker, type ChunkSizes, gearTable, STANDARD } from '../../src/ts/util/fastcdc.ts'

const SMALL: ChunkSizes = { minSize: 4 << 10, averageSize: 16 << 10, maxSize: 64 << 10 }
const SEED = Uint8Array.from({ length: 32 }, (_, i) => i)
const M64 = (1n << 64n) - 1n

it('owns the unfinished tail when the caller reuses a read buffer', async () => {
  const chunker = new Chunker(await gearTable())
  const bytes = new Uint8Array([1, 2, 3])
  expect(chunker.update(bytes)).toEqual([])
  bytes.fill(4)
  expect(chunker.finish()).toEqual(new Uint8Array([1, 2, 3]))
})

it('keeps the original sizes and bytes across several updates and chunk boundaries', async () => {
  const sizes = { ...SMALL }
  const data = randomData(256 << 10, 17n)
  const gear = await gearTable()
  const expected = new Chunker(gear, SMALL)
  const actual = new Chunker(gear, sizes)
  sizes.maxSize = 8
  const buffer = Buffer.alloc(8192)
  const chunks: Uint8Array[] = []
  for (let offset = 0; offset < data.length; offset += buffer.length) {
    buffer.set(data.subarray(offset, offset + buffer.length))
    chunks.push(...actual.update(buffer))
    buffer.fill(0)
  }
  const last = actual.finish()
  if (last) chunks.push(last)
  const reference = expected.update(data)
  const tail = expected.finish()
  if (tail) reference.push(tail)
  expect(chunks.map((c) => c.length)).toEqual(reference.map((c) => c.length))
  expect(Buffer.concat(chunks).equals(data)).toBe(true)
  expect(Object.isFrozen(STANDARD)).toBe(true)
})

/** SplitMix64, 8 little-endian bytes per step (`ChunkerTests.randomData`). */
function randomData(count: number, seed: bigint): Uint8Array {
  const out = new Uint8Array(count + 8)
  const view = new DataView(out.buffer)
  let state = seed
  for (let offset = 0; offset < count; offset += 8) {
    state = (state + 0x9e3779b97f4a7c15n) & M64
    let z = state
    z = ((z ^ (z >> 30n)) * 0xbf58476d1ce4e5b9n) & M64
    z = ((z ^ (z >> 27n)) * 0x94d049bb133111ebn) & M64
    view.setBigUint64(offset, z ^ (z >> 31n), true)
  }
  return out.subarray(0, count)
}

/** Where the chunks end, the stream fed in pieces of `pieceSize`. */
async function ends(data: Uint8Array, sizes: ChunkSizes, seed?: Uint8Array, pieceSize = 1 << 20): Promise<number[]> {
  const chunker = new Chunker(await gearTable(seed), sizes)
  const chunks: Uint8Array[] = []
  for (let offset = 0; offset < data.length; offset += pieceSize) chunks.push(...chunker.update(data.subarray(offset, offset + pieceSize)))
  const last = chunker.finish()
  if (last) chunks.push(last)
  let offset = 0
  return chunks.map((c) => (offset += c.length))
}

const sha256 = (data: Uint8Array) => createHash('sha256').update(data).digest('hex')

describe('the chunker', () => {
  it('reads the same test data as the Swift tests', () => {
    expect(sha256(randomData(1 << 20, 1n))).toBe('85b66b3a5816d686deb42f2d2473d9a7121ceb75c822b838f958c76ca86ed8ea')
  })

  it('cuts where the small vectors say, with and without a seed', async () => {
    const data = randomData(1 << 20, 1n)
    expect(await ends(data, SMALL)).toEqual([
      17625, 36711, 49565, 54085, 73438, 90577, 116233, 139958, 144429, 164126, 177031, 204282, 222222, 244041, 260493, 269508,
      287552, 304091, 321080, 337885, 354985, 371273, 388320, 408359, 425445, 456093, 475613, 490659, 511077, 531788, 550076,
      568279, 588904, 610041, 630878, 646748, 665917, 676521, 694787, 712379, 717854, 745817, 756944, 774158, 802414, 827137,
      835280, 852402, 860889, 881600, 899593, 916141, 937563, 954901, 975125, 991674, 1_010_969, 1_027_788, 1_044_278,
      1_048_576,
    ])
    expect(await ends(data, SMALL, SEED)).toEqual([
      23119, 44960, 68870, 87538, 100073, 126367, 148999, 166412, 191376, 198678, 222045, 243411, 263909, 278780, 295644, 309764,
      335027, 351604, 373494, 390151, 407301, 425156, 443875, 463711, 486940, 497488, 522508, 541330, 561066, 573214, 582001,
      595203, 621916, 646435, 664703, 681707, 700126, 717732, 734673, 742912, 771134, 794376, 814403, 832279, 852464, 869082,
      885517, 889621, 906877, 923573, 940895, 965337, 969603, 977062, 999444, 1_015_428, 1_040_890, 1_048_576,
    ])
  })

  it('cuts where the standard vectors say, with and without a seed', async () => {
    const data = randomData(12 << 20, 2n)
    expect(sha256(data)).toBe('7a813788ca067c6d24cf106c6b5701c1f8a512dc98cbae3fb4de61006af8c31f')
    expect(await ends(data, STANDARD)).toEqual([
      1_173_155, 2_258_986, 3_315_429, 4_418_968, 5_587_405, 5_921_319, 7_231_542, 8_759_605, 9_654_784, 11_478_853, 12_571_490,
      12_582_912,
    ])
    expect(await ends(data, STANDARD, SEED)).toEqual([
      1_055_574, 2_142_288, 3_241_877, 4_152_814, 4_469_648, 5_874_977, 7_234_794, 8_365_628, 9_614_273, 10_248_518, 11_782_884,
      12_582_912,
    ])
  })

  it("cuts the same whatever pieces the stream comes in", async () => {
    const data = randomData(1 << 20, 4n)
    const whole = await ends(data, SMALL, SEED, data.length)
    for (const piece of [1, 7, 4096, 65_537]) expect(await ends(data, SMALL, SEED, piece)).toEqual(whole)
  })

  it('makes no chunk of an empty stream, and one of a short one', async () => {
    expect(await ends(new Uint8Array(0), STANDARD)).toEqual([])
    expect(await ends(new Uint8Array(10), STANDARD)).toEqual([10])
  })
})
