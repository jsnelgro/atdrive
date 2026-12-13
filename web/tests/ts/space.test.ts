import { describe, expect, it } from 'vitest'
import { local } from '../../src/ts/services/space.ts'

describe('space addresses', () => {
  it('read back from the form the PDS writes', () => {
    expect(local('at:space/did:plc:abc/my.bulletin.board/home')).toBe('at://did:plc:abc/space/my.bulletin.board/home')
    expect(local('at://did:plc:abc/space/my.bulletin.board/home')).toBe('at://did:plc:abc/space/my.bulletin.board/home')
    expect(local('at://did:plc:abc/my.bulletin.board/home')).toBeUndefined()
    expect(local('at:space/did:plc:abc/my.bulletin.board')).toBeUndefined()
  })
})
