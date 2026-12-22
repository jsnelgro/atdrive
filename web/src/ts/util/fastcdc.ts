// Content-defined chunking: FastCDC with normalized chunking at level 2, as the Swift client's
// `Chunker` (docs/FORMAT.md, "Chunking"). Boundaries follow the content, so an edit changes only
// the chunks around it; and every client cutting the same way means a file the drive already
// has costs nothing to upload again. `tests/ts/fastcdc.test.ts` checks the fixed vectors
// `ChunkerTests` checks (`Tests/vectors/chunker_vectors.py` computes them).
//
// The gear hash is 64 bits, kept here as two 32-bit halves: JavaScript's numbers are exact only
// to 53 bits, and BigInt is far too slow for a loop that runs once per byte.

export type ChunkSizes = { minSize: number; averageSize: number; maxSize: number }

/** What the drive uses: 256 KiB to 4 MiB, about 1 MiB on average. The maximum stays under
 * self-hosted PDSes' 5 MB blob limit. */
export const STANDARD = Object.freeze({ minSize: 256 << 10, averageSize: 1 << 20, maxSize: 4 << 20 })

/** The gear table: one random 64-bit value per byte value, as high and low halves. */
export type Gear = { hi: Uint32Array; lo: Uint32Array }

/** The gear table for a seed (32 bytes): HKDF-SHA256 of it, no salt, info `app.atdrive chunker
 * gear table`, read as 256 little-endian 64-bit values. No seed (a plain drive) is 32 zero bytes. */
export async function gearTable(seed?: Uint8Array): Promise<Gear> {
  const ikm = seed ?? new Uint8Array(32)
  if (ikm.length !== 32) throw new Error('a chunker seed is 32 bytes')
  const base = await crypto.subtle.importKey('raw', ikm.slice().buffer as ArrayBuffer, 'HKDF', false, ['deriveBits'])
  const bits = await crypto.subtle.deriveBits(
    { name: 'HKDF', hash: 'SHA-256', salt: new Uint8Array(0), info: new TextEncoder().encode('app.atdrive chunker gear table') },
    base,
    256 * 64,
  )
  const view = new DataView(bits)
  const hi = new Uint32Array(256)
  const lo = new Uint32Array(256)
  for (let i = 0; i < 256; i++) {
    lo[i] = view.getUint32(8 * i, true)
    hi[i] = view.getUint32(8 * i + 4, true)
  }
  return { hi, lo }
}

/** The top `n` bits of 64, as halves. */
function topBits(n: number): { hi: number; lo: number } {
  return n <= 32 ? { hi: (0xffffffff << (32 - n)) >>> 0, lo: 0 } : { hi: 0xffffffff, lo: (0xffffffff << (64 - n)) >>> 0 }
}

/**
 * Cuts a stream into chunks: feed it to `update` and end it with `finish`. Where the chunks end
 * doesn't depend on how the stream is split into pieces.
 */
export class Chunker {
  private readonly sizes: Readonly<ChunkSizes>
  private readonly small: { hi: number; lo: number }
  private readonly large: { hi: number; lo: number }
  /** The current chunk's pieces, until its end is found. */
  private pending: Uint8Array[] = []
  private length = 0
  private hashHi = 0
  private hashLo = 0

  constructor(
    private readonly gear: Gear,
    sizes: ChunkSizes = STANDARD,
  ) {
    const { minSize, averageSize, maxSize } = sizes
    this.sizes = { minSize, averageSize, maxSize }
    if (!(0 < minSize && minSize <= averageSize && averageSize <= maxSize)) throw new Error('chunk sizes out of order')
    if ((averageSize & (averageSize - 1)) !== 0 || averageSize < 8) throw new Error("the average chunk size isn't a power of two, 8 or more")
    // Below the average size a chunk ends where log2(average) + 2 bits are zero, above it
    // log2(average) - 2: chunks shorter or longer than average get rarer.
    const bits = Math.log2(averageSize)
    this.small = topBits(Math.min(bits + 2, 64))
    this.large = topBits(Math.max(bits - 2, 1))
  }

  /** Adds a piece and returns the chunks it completes. The caller may reuse the input immediately. */
  update(data: Uint8Array): Uint8Array[] {
    const chunks: Uint8Array[] = []
    let start = 0
    for (const end of this.findEnds(data)) {
      this.pending.push(data.subarray(start, end))
      chunks.push(this.take())
      start = end
    }
    // Only the unfinished tail survives this call. Copy it even for Buffer inputs,
    // whose slice() would give another view of the caller's storage.
    if (start < data.length) this.pending.push(new Uint8Array(data.subarray(start)))
    return chunks
  }

  /** Ends the stream: its last chunk, if any bytes are left. */
  finish(): Uint8Array | undefined {
    const last = this.pending.length ? this.take() : undefined
    this.length = 0
    this.hashHi = 0
    this.hashLo = 0
    return last && last.length ? last : undefined
  }

  private take(): Uint8Array {
    const parts = this.pending
    this.pending = []
    if (parts.length === 1) return new Uint8Array(parts[0]!)
    const out = new Uint8Array(parts.reduce((n, p) => n + p.length, 0))
    let offset = 0
    for (const part of parts) {
      out.set(part, offset)
      offset += part.length
    }
    return out
  }

  /** Where chunks end in `bytes`, continuing the current one. A chunk ends before the byte whose
   * hash matches (as in the paper), or at the maximum size. Hashing starts at the minimum size:
   * the bytes before it can't end a chunk, so they're skipped. */
  private findEnds(bytes: Uint8Array): number[] {
    const { minSize, averageSize, maxSize } = this.sizes
    const gearHi = this.gear.hi
    const gearLo = this.gear.lo
    const { hi: smallHi, lo: smallLo } = this.small
    const { hi: largeHi, lo: largeLo } = this.large
    const ends: number[] = []
    let length = this.length
    let hi = this.hashHi
    let lo = this.hashLo
    let index = 0
    const count = bytes.length
    while (index < count) {
      if (length < minSize) {
        const skip = Math.min(minSize - length, count - index)
        index += skip
        length += skip
        continue
      }
      let found = false
      while (index < count && length < averageSize) {
        // hash = (hash << 1) + gear[byte], mod 2^64.
        const b = bytes[index]!
        const shiftedLo = lo * 2
        const sum = (shiftedLo >>> 0) + gearLo[b]!
        hi = (((hi << 1) | (lo >>> 31)) + gearHi[b]! + (sum > 0xffffffff ? 1 : 0)) >>> 0
        lo = sum >>> 0
        if ((hi & smallHi) === 0 && (lo & smallLo) === 0) {
          found = true
          break
        }
        index++
        length++
      }
      while (!found && index < count && length < maxSize) {
        const b = bytes[index]!
        const shiftedLo = lo * 2
        const sum = (shiftedLo >>> 0) + gearLo[b]!
        hi = (((hi << 1) | (lo >>> 31)) + gearHi[b]! + (sum > 0xffffffff ? 1 : 0)) >>> 0
        lo = sum >>> 0
        if ((hi & largeHi) === 0 && (lo & largeLo) === 0) {
          found = true
          break
        }
        index++
        length++
      }
      if (found || length === maxSize) {
        ends.push(index)
        length = 0
        hi = 0
        lo = 0
      }
    }
    this.length = length
    this.hashHi = hi
    this.hashLo = lo
    return ends
  }
}
