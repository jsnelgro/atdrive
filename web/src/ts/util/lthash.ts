// The set hash of a repo's records (`LtHash` in `@atproto/space`), computed faster.
//
// Each element (`<collection>/<rkey>/<cid>`) is expanded with BLAKE3 in XOF mode to 2,048 bytes,
// read as 1,024 little-endian u16 lanes, and summed into the state mod 2^16. The reference does
// that with `@noble/hashes`' general BLAKE3, which allocates for each element and is the slowest
// part of reading a large repo (50,000 records: ~1.6 million compressions, about 6 seconds in a
// phone-class worker). Here the same BLAKE3 is specialized to what an element is, one chunk
// (up to 1,024 bytes; anything longer goes to the reference), with each output block added
// straight into the lanes, and nothing allocated per element. `tests/ts/lthash.test.ts` checks it
// against the reference.

import { LtHash } from '@atproto/space'

const LANES = 1024
const OUT_BLOCKS = 32 // 2,048 bytes of output, 64 bytes a block
const CHUNK_LEN = 1024

const IV = new Uint32Array([0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19])
const CHUNK_START = 1
const CHUNK_END = 2
const ROOT = 8

/** The message word each G takes in each of the 7 rounds (BLAKE3's permutation, applied ahead). */
const SCHEDULE = (() => {
  const permutation = [2, 6, 3, 10, 7, 0, 4, 13, 1, 11, 12, 5, 9, 14, 15, 8]
  const rounds: number[] = []
  let order = Array.from({ length: 16 }, (_, i) => i)
  for (let r = 0; r < 7; r++) {
    rounds.push(...order)
    order = permutation.map((p) => order[p]!)
  }
  return new Uint8Array(rounds)
})()

const encoder = new TextEncoder()
const input = new Uint8Array(CHUNK_LEN)
const block = new Uint32Array(16)
const cv = new Uint32Array(8)
const out = new Uint32Array(16)

/**
 * BLAKE3's compression function: `out` gets all 16 words (the extended output). Unrolled, on
 * locals: this is the loop the whole hash spends its time in.
 */
function compress(h: Uint32Array, m: Uint32Array, counter: number, blockLen: number, flags: number, o: Uint32Array): void {
  let s0 = h[0]!, s1 = h[1]!, s2 = h[2]!, s3 = h[3]!, s4 = h[4]!, s5 = h[5]!, s6 = h[6]!, s7 = h[7]!
  let s8 = 0x6a09e667, s9 = 0xbb67ae85, s10 = 0x3c6ef372, s11 = 0xa54ff53a
  let s12 = counter | 0, s13 = 0, s14 = blockLen, s15 = flags
  for (let r = 0; r < 7 * 16; r += 16) {
    const S = SCHEDULE
    // Columns.
    s0 = (s0 + s4 + m[S[r]!]!) | 0; s12 ^= s0; s12 = (s12 >>> 16) | (s12 << 16)
    s8 = (s8 + s12) | 0; s4 ^= s8; s4 = (s4 >>> 12) | (s4 << 20)
    s0 = (s0 + s4 + m[S[r + 1]!]!) | 0; s12 ^= s0; s12 = (s12 >>> 8) | (s12 << 24)
    s8 = (s8 + s12) | 0; s4 ^= s8; s4 = (s4 >>> 7) | (s4 << 25)

    s1 = (s1 + s5 + m[S[r + 2]!]!) | 0; s13 ^= s1; s13 = (s13 >>> 16) | (s13 << 16)
    s9 = (s9 + s13) | 0; s5 ^= s9; s5 = (s5 >>> 12) | (s5 << 20)
    s1 = (s1 + s5 + m[S[r + 3]!]!) | 0; s13 ^= s1; s13 = (s13 >>> 8) | (s13 << 24)
    s9 = (s9 + s13) | 0; s5 ^= s9; s5 = (s5 >>> 7) | (s5 << 25)

    s2 = (s2 + s6 + m[S[r + 4]!]!) | 0; s14 ^= s2; s14 = (s14 >>> 16) | (s14 << 16)
    s10 = (s10 + s14) | 0; s6 ^= s10; s6 = (s6 >>> 12) | (s6 << 20)
    s2 = (s2 + s6 + m[S[r + 5]!]!) | 0; s14 ^= s2; s14 = (s14 >>> 8) | (s14 << 24)
    s10 = (s10 + s14) | 0; s6 ^= s10; s6 = (s6 >>> 7) | (s6 << 25)

    s3 = (s3 + s7 + m[S[r + 6]!]!) | 0; s15 ^= s3; s15 = (s15 >>> 16) | (s15 << 16)
    s11 = (s11 + s15) | 0; s7 ^= s11; s7 = (s7 >>> 12) | (s7 << 20)
    s3 = (s3 + s7 + m[S[r + 7]!]!) | 0; s15 ^= s3; s15 = (s15 >>> 8) | (s15 << 24)
    s11 = (s11 + s15) | 0; s7 ^= s11; s7 = (s7 >>> 7) | (s7 << 25)

    // Diagonals.
    s0 = (s0 + s5 + m[S[r + 8]!]!) | 0; s15 ^= s0; s15 = (s15 >>> 16) | (s15 << 16)
    s10 = (s10 + s15) | 0; s5 ^= s10; s5 = (s5 >>> 12) | (s5 << 20)
    s0 = (s0 + s5 + m[S[r + 9]!]!) | 0; s15 ^= s0; s15 = (s15 >>> 8) | (s15 << 24)
    s10 = (s10 + s15) | 0; s5 ^= s10; s5 = (s5 >>> 7) | (s5 << 25)

    s1 = (s1 + s6 + m[S[r + 10]!]!) | 0; s12 ^= s1; s12 = (s12 >>> 16) | (s12 << 16)
    s11 = (s11 + s12) | 0; s6 ^= s11; s6 = (s6 >>> 12) | (s6 << 20)
    s1 = (s1 + s6 + m[S[r + 11]!]!) | 0; s12 ^= s1; s12 = (s12 >>> 8) | (s12 << 24)
    s11 = (s11 + s12) | 0; s6 ^= s11; s6 = (s6 >>> 7) | (s6 << 25)

    s2 = (s2 + s7 + m[S[r + 12]!]!) | 0; s13 ^= s2; s13 = (s13 >>> 16) | (s13 << 16)
    s8 = (s8 + s13) | 0; s7 ^= s8; s7 = (s7 >>> 12) | (s7 << 20)
    s2 = (s2 + s7 + m[S[r + 13]!]!) | 0; s13 ^= s2; s13 = (s13 >>> 8) | (s13 << 24)
    s8 = (s8 + s13) | 0; s7 ^= s8; s7 = (s7 >>> 7) | (s7 << 25)

    s3 = (s3 + s4 + m[S[r + 14]!]!) | 0; s14 ^= s3; s14 = (s14 >>> 16) | (s14 << 16)
    s9 = (s9 + s14) | 0; s4 ^= s9; s4 = (s4 >>> 12) | (s4 << 20)
    s3 = (s3 + s4 + m[S[r + 15]!]!) | 0; s14 ^= s3; s14 = (s14 >>> 8) | (s14 << 24)
    s9 = (s9 + s14) | 0; s4 ^= s9; s4 = (s4 >>> 7) | (s4 << 25)
  }
  o[0] = s0 ^ s8; o[1] = s1 ^ s9; o[2] = s2 ^ s10; o[3] = s3 ^ s11
  o[4] = s4 ^ s12; o[5] = s5 ^ s13; o[6] = s6 ^ s14; o[7] = s7 ^ s15
  o[8] = s8 ^ h[0]!; o[9] = s9 ^ h[1]!; o[10] = s10 ^ h[2]!; o[11] = s11 ^ h[3]!
  o[12] = s12 ^ h[4]!; o[13] = s13 ^ h[5]!; o[14] = s14 ^ h[6]!; o[15] = s15 ^ h[7]!
}

/** Loads 64 bytes of `input` from `offset` (zero past `end`) into `block`, little-endian. */
function load(offset: number, end: number): void {
  for (let w = 0; w < 16; w++) {
    let word = 0
    for (let b = 3; b >= 0; b--) {
      const i = offset + w * 4 + b
      word = (word << 8) | (i < end ? input[i]! : 0)
    }
    block[w] = word
  }
}

/** Adds `element`'s expansion to `lanes` (`sign` 1), or takes it away (-1). */
function fold(lanes: Uint16Array, element: string, sign: 1 | -1): boolean {
  const { read, written } = encoder.encodeInto(element, input)
  if (read < element.length || written > CHUNK_LEN) return false
  // One chunk: every block but the last chains the CV; the last is the root, whose output is
  // extended by its counter.
  cv.set(IV)
  let offset = 0
  let flags = CHUNK_START
  while (written - offset > 64) {
    load(offset, written)
    compress(cv, block, 0, 64, flags, out)
    for (let i = 0; i < 8; i++) cv[i] = out[i]!
    offset += 64
    flags = 0
  }
  load(offset, written)
  const blockLen = written - offset
  flags |= CHUNK_END | ROOT
  for (let n = 0; n < OUT_BLOCKS; n++) {
    compress(cv, block, n, blockLen, flags, out)
    const base = n * 32
    for (let w = 0; w < 16; w++) {
      const word = out[w]!
      const at = base + w * 2
      lanes[at] = lanes[at]! + sign * (word & 0xffff)
      lanes[at + 1] = lanes[at + 1]! + sign * (word >>> 16)
    }
  }
  return true
}

/** A set hash, as `LtHash` keeps it (2,048 bytes, `state()`), with faster adds and removes. */
export class SetHash {
  private readonly bytes: Uint8Array
  private readonly lanes: Uint16Array

  constructor(state?: Uint8Array) {
    const buffer = new ArrayBuffer(LANES * 2)
    this.bytes = new Uint8Array(buffer)
    this.lanes = new Uint16Array(buffer)
    if (state) {
      if (state.length !== LANES * 2) throw new TypeError(`a set hash's state is ${LANES * 2} bytes, not ${state.length}`)
      this.bytes.set(state)
    }
  }

  add(element: string): this {
    if (!fold(this.lanes, element, 1)) this.reference((h) => h.add(element))
    return this
  }

  remove(element: string): this {
    if (!fold(this.lanes, element, -1)) this.reference((h) => h.remove(element))
    return this
  }

  /** An element longer than a chunk (no record path is): the reference's own code. */
  private reference(f: (h: LtHash) => void): void {
    const h = new LtHash(this.bytes)
    f(h)
    this.bytes.set(h.state())
  }

  state(): Uint8Array {
    return new Uint8Array(this.bytes)
  }
}
