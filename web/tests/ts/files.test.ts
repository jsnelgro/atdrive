import { describe, expect, it } from 'vitest'
import { parseRange } from '../../src/ts/services/files.ts'

describe('ranges', () => {
  it('serve the whole file without one', () => {
    expect(parseRange(null, 10)).toEqual({ start: 0, end: 9, partial: false })
  })
  it('read the three forms', () => {
    expect(parseRange('bytes=2-5', 10)).toEqual({ start: 2, end: 5, partial: true })
    expect(parseRange('bytes=4-', 10)).toEqual({ start: 4, end: 9, partial: true })
    expect(parseRange('bytes=-3', 10)).toEqual({ start: 7, end: 9, partial: true })
    expect(parseRange('bytes=8-100', 10)).toEqual({ start: 8, end: 9, partial: true })
  })
  it("refuse what the file can't satisfy", () => {
    expect(parseRange('bytes=10-', 10)).toBeNull()
    expect(parseRange('bytes=5-2', 10)).toBeNull()
  })
  it('serve an empty file whole', () => {
    expect(parseRange('bytes=0-', 0)).toEqual({ start: 0, end: -1, partial: false })
  })
})
