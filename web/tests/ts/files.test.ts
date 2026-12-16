import { describe, expect, it } from 'vitest'
import { fetchedAhead, parseRange } from '../../src/ts/services/files.ts'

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

describe('fetching ahead', () => {
  /** Fetches that resolve when told, noting how many are on their way at once. */
  function fetches() {
    const pending = new Map<number, () => void>()
    const state = { started: [] as number[], most: 0 }
    const fetch = (n: number) =>
      new Promise<number>((resolve) => {
        state.started.push(n)
        pending.set(n, () => {
          pending.delete(n)
          resolve(n)
        })
        state.most = Math.max(state.most, pending.size)
      })
    const settle = () => new Promise((r) => setTimeout(r, 0))
    return { fetch, pending, state, settle }
  }

  it('gives every item, in order, with no more than the most at once', async () => {
    const items = Array.from({ length: 20 }, (_, i) => i)
    const { fetch, pending, state, settle } = fetches()
    const got: number[] = []
    let done = false
    const reading = (async () => {
      for await (const n of fetchedAhead(items, fetch, 4)) got.push(n)
      done = true
    })()
    // Out of order: the newest first, as a network might.
    while (!done) {
      await settle()
      const newest = [...pending.keys()].pop()
      if (newest !== undefined) pending.get(newest)!()
    }
    await reading
    expect(got).toEqual(items)
    expect(state.most).toBe(4)
  })

  it('starts with one, and widens as they arrive', async () => {
    const { fetch, pending, state, settle } = fetches()
    const chunks = fetchedAhead([0, 1, 2, 3, 4, 5, 6, 7], fetch, 6)
    const first = chunks.next()
    await settle()
    expect(state.started).toEqual([0])
    pending.get(0)!()
    expect((await first).value).toBe(0)
    expect(state.started).toEqual([0, 1, 2, 3])
  })

  it('starts nothing more once the reader stops', async () => {
    const { fetch, pending, state, settle } = fetches()
    const chunks = fetchedAhead([0, 1, 2, 3, 4, 5, 6, 7], fetch, 6)
    const first = chunks.next()
    await settle()
    pending.get(0)!()
    await first
    await chunks.return(undefined)
    for (const resolve of [...pending.values()]) resolve()
    await settle()
    expect(state.started).toEqual([0, 1, 2, 3])
  })

  it('fails with the fetch that failed, when it comes to it', async () => {
    const chunks = fetchedAhead([0, 1, 2], (n) => (n === 1 ? Promise.reject(new Error('gone')) : Promise.resolve(n)), 3)
    expect((await chunks.next()).value).toBe(0)
    await expect(chunks.next()).rejects.toThrow('gone')
  })
})
