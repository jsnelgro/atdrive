import { LtHash } from '@atproto/space'
import { describe, expect, it } from 'vitest'
import { SetHash } from '../../src/ts/util/lthash.ts'

const random = (seed: number) => () => {
  seed = (seed * 1103515245 + 12345) & 0x7fffffff
  return seed
}

describe('SetHash', () => {
  it('matches the reference LtHash, for elements of every length a block boundary can make', () => {
    const next = random(7)
    for (const length of [0, 1, 31, 63, 64, 65, 91, 127, 128, 129, 500, 1023, 1024, 1025, 3000]) {
      const element = Array.from({ length }, () => String.fromCharCode(32 + (next() % 90))).join('')
      const ours = new SetHash().add(element).state()
      const theirs = new LtHash().add(element).state()
      expect(ours, `length ${length}`).toEqual(theirs)
    }
  })

  it('adds and removes as the reference does, from a kept state', () => {
    const elements = Array.from({ length: 200 }, (_, i) => `app.atdrive.node/3mfile${i}/bafyreigh2akiscaildcqabsyg3dfr6chu3fgpregiymsck7e7aqa4s5${i}`)
    const ref = new LtHash()
    const ours = new SetHash()
    for (const e of elements) {
      ref.add(e)
      ours.add(e)
    }
    expect(ours.state()).toEqual(ref.state())
    const again = new SetHash(ours.state())
    const refAgain = new LtHash(ref.state())
    for (const e of elements.slice(0, 50)) {
      again.remove(e)
      refAgain.remove(e)
    }
    again.add('é ünïcode/ключ/☃')
    refAgain.add('é ünïcode/ключ/☃')
    expect(again.state()).toEqual(refAgain.state())
  })
})
