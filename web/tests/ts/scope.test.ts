import { describe, expect, it } from 'vitest'
import { scope } from '../../src/ts/oauthMetadata.ts'

describe('the OAuth scope', () => {
  it('names no space type: a PDS refuses to sign in unless it can look up its lexicon, and ours are not published', () => {
    const types = scope
      .split(' ')
      .filter((s) => s.startsWith('space:'))
      .map((s) => s.slice('space:'.length).split('?')[0])
    expect(types.length).toBeGreaterThan(0)
    expect(types.every((t) => t === '*')).toBe(true)
  })
})

describe('the Spaces folder', () => {
  it('needs no other sign-in: the scope already reads every space, of any type and authority', () => {
    expect(scope.split(' ')).toContain('space:*?authority=*&action=read')
  })
})
