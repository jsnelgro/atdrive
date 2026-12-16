// TIDs (atproto's timestamp IDs): 53 bits of microseconds since the epoch and a 10-bit clock ID,
// in base32-sortable, 13 characters. Record keys for nodes, versions and devices (`TIDSource` in
// the Swift client).

const ALPHABET = '234567abcdefghijklmnopqrstuvwxyz'

/** This worker's clock ID: random, so two browsers writing at the same microsecond differ. */
const clockID = BigInt(crypto.getRandomValues(new Uint16Array(1))[0]! & 0x3ff)
let last = 0n

/** A new TID, later than every one this worker made before (a change's version is later than
 * the one it follows, and two made at once don't collide). */
export function tid(): string {
  let micros = BigInt(Date.now()) * 1000n
  if (micros <= last) micros = last + 1n
  last = micros
  let n = (micros << 10n) | clockID
  let out = ''
  for (let i = 0; i < 13; i++) {
    out = ALPHABET[Number(n & 31n)]! + out
    n >>= 5n
  }
  return out
}
