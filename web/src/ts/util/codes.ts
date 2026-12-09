// Pairing codes and recovery keys (docs/FORMAT.md, "Pairing and verification codes" and "The
// recovery key"; `PairingCode` and `RecoveryKey` in the Swift client).

import { buffer, concat, utf8 } from './bytes.ts'

/** SHA-256 of the label, a zero byte, each string and a zero byte, then each key; every 8 bytes
 * of the digest, big-endian, modulo 10^10, give 10 digits; shown in groups of 5. */
export async function code(label: string, strings: string[], keys: Uint8Array[], digits: number): Promise<string> {
  const input = concat(utf8(label + '\0'), ...strings.map((s) => utf8(s + '\0')), ...keys)
  const digest = new Uint8Array(await crypto.subtle.digest('SHA-256', buffer(input)))
  let text = ''
  for (let block = 0; block < digits / 10; block++) {
    let n = 0n
    for (const byte of digest.subarray(block * 8, block * 8 + 8)) n = (n << 8n) | BigInt(byte)
    text += (n % 10_000_000_000n).toString().padStart(10, '0')
  }
  return text.match(/.{5}/g)!.join(' ')
}

export const requestCode = (space: string, device: Uint8Array) => code('atdrive pairing request v3', [space], [device], 20)

export const approvalCode = (space: string, approver: Uint8Array, device: Uint8Array) =>
  code('atdrive pairing approval v3', [space], [approver, device], 20)

const ALPHABET = '0123456789ABCDEFGHJKMNPQRSTVWXYZ'

export class RecoveryKeyError extends Error {
  constructor(readonly kind: 'malformed' | 'typo') {
    super(kind === 'typo' ? "that recovery key has a typo" : "that isn't a recovery key")
  }
}

/** A recovery key as typed (56 Crockford base32 characters, dashes and spaces ignored, I/L read
 * as 1 and O as 0): its 32 bytes, its checksum checked. */
export async function parseRecoveryKey(text: string): Promise<Uint8Array> {
  const values: number[] = []
  for (const c of text.toUpperCase()) {
    if (/\s|-/.test(c)) continue
    const normalized = c === 'I' || c === 'L' ? '1' : c === 'O' ? '0' : c
    const value = ALPHABET.indexOf(normalized)
    if (value < 0) throw new RecoveryKeyError('malformed')
    values.push(value)
  }
  if (values.length !== 56) throw new RecoveryKeyError('malformed')
  const bytes: number[] = []
  let bits = 0
  let acc = 0
  for (const v of values) {
    acc = (acc << 5) | v
    bits += 5
    if (bits >= 8) {
      bytes.push((acc >> (bits - 8)) & 0xff)
      bits -= 8
    }
  }
  const raw = Uint8Array.from(bytes.slice(0, 32))
  const digest = new Uint8Array(
    await crypto.subtle.digest('SHA-256', buffer(concat(utf8('atdrive recovery key checksum v1'), raw))),
  )
  if (!digest.subarray(0, 3).every((b, i) => b === bytes[32 + i])) throw new RecoveryKeyError('typo')
  return raw
}
