// Small files of each kind the web client previews, made here (no binaries in the repo).

import { crc32, deflateSync } from 'node:zlib'

const latin1 = (text: string) => Uint8Array.from(text, (c) => c.charCodeAt(0))

/** A PDF of `pages` pages, each saying `Hello PDF, page n` in Helvetica (not embedded). */
export function pdf(pages = 2): Uint8Array {
  const objects: string[] = []
  const pageIds = Array.from({ length: pages }, (_, i) => 4 + i * 2)
  objects[1] = '<< /Type /Catalog /Pages 2 0 R >>'
  objects[2] = `<< /Type /Pages /Kids [${pageIds.map((id) => `${id} 0 R`).join(' ')}] /Count ${pages} >>`
  objects[3] = '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>'
  pageIds.forEach((id, i) => {
    const content = `BT /F1 24 Tf 40 70 Td (Hello PDF, page ${i + 1}) Tj ET`
    objects[id] = `<< /Type /Page /Parent 2 0 R /MediaBox [0 0 360 144] /Contents ${id + 1} 0 R /Resources << /Font << /F1 3 0 R >> >> >>`
    objects[id + 1] = `<< /Length ${content.length} >>\nstream\n${content}\nendstream`
  })
  let out = '%PDF-1.4\n'
  const offsets: number[] = []
  for (let n = 1; n < objects.length; n++) {
    offsets[n] = out.length
    out += `${n} 0 obj\n${objects[n]}\nendobj\n`
  }
  const xref = out.length
  out += `xref\n0 ${objects.length}\n0000000000 65535 f \n`
  for (let n = 1; n < objects.length; n++) out += `${String(offsets[n]).padStart(10, '0')} 00000 n \n`
  out += `trailer\n<< /Size ${objects.length} /Root 1 0 R >>\nstartxref\n${xref}\n%%EOF\n`
  return latin1(out)
}

/** A `size`×`size` PNG, all one color. */
export function png(size = 4, rgb: [number, number, number] = [220, 40, 40]): Uint8Array {
  const chunk = (type: string, data: Uint8Array) => {
    const out = Buffer.alloc(12 + data.length)
    out.writeUInt32BE(data.length, 0)
    out.write(type, 4, 'latin1')
    Buffer.from(data).copy(out, 8)
    out.writeUInt32BE(crc32(Buffer.concat([Buffer.from(type, 'latin1'), Buffer.from(data)])), 8 + data.length)
    return out
  }
  const header = Buffer.alloc(13)
  header.writeUInt32BE(size, 0)
  header.writeUInt32BE(size, 4)
  header[8] = 8 // bit depth
  header[9] = 2 // RGB
  const raw = Buffer.alloc(size * (1 + size * 3))
  for (let y = 0; y < size; y++) for (let x = 0; x < size; x++) raw.set(rgb, y * (1 + size * 3) + 1 + x * 3)
  return new Uint8Array(
    Buffer.concat([Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]), chunk('IHDR', header), chunk('IDAT', deflateSync(raw)), chunk('IEND', new Uint8Array(0))]),
  )
}

/** A WAV of `seconds` of a 440 Hz tone (8 kHz, 8-bit, mono). */
export function wav(seconds = 1): Uint8Array {
  const rate = 8000
  const samples = Math.floor(rate * seconds)
  const out = Buffer.alloc(44 + samples)
  out.write('RIFF', 0, 'latin1')
  out.writeUInt32LE(36 + samples, 4)
  out.write('WAVEfmt ', 8, 'latin1')
  out.writeUInt32LE(16, 16)
  out.writeUInt16LE(1, 20) // PCM
  out.writeUInt16LE(1, 22) // mono
  out.writeUInt32LE(rate, 24)
  out.writeUInt32LE(rate, 28)
  out.writeUInt16LE(1, 32)
  out.writeUInt16LE(8, 34)
  out.write('data', 36, 'latin1')
  out.writeUInt32LE(samples, 40)
  for (let i = 0; i < samples; i++) out[44 + i] = 128 + Math.round(100 * Math.sin((2 * Math.PI * 440 * i) / rate))
  return new Uint8Array(out)
}
