import { readFileSync } from 'node:fs'
import { describe, expect, it } from 'vitest'
import { clientMetadata, scope, scopeFor, spacesScope } from '../../src/ts/oauthMetadata.ts'

const spaceTypes = (s: string) =>
  s
    .split(' ')
    .filter((part) => part.startsWith('space:'))
    .map((part) => part.slice('space:'.length).split('?')[0])

describe('the OAuth scope', () => {
  it("names ATDrive's space types, not every space: the consent screen has nothing to warn about", () => {
    const types = spaceTypes(scope)
    expect(types.length).toBeGreaterThan(0)
    expect(types.every((t) => t === 'app.atdrive.drive' || t === 'app.atdrive.inbox')).toBe(true)
  })

  it("writes this browser's device record, in your own drive only", () => {
    expect(scope.split(' ')).toContain('space:app.atdrive.drive?collection=app.atdrive.device&action=create&action=update')
  })
})

describe('the Spaces folder', () => {
  it('asks for every space only when switched on', () => {
    expect(spacesScope).toBe('space:*?authority=*&action=read')
    expect(scopeFor(false)).toBe(scope)
    expect(scopeFor(true).split(' ')).toEqual([...scope.split(' '), spacesScope])
  })

  it('is declared in the metadata, as the PDS requires of any scope asked for', () => {
    for (const origin of ['https://my.atdrive.app', 'http://localhost:5173']) {
      const metadata = clientMetadata(origin)
      expect(metadata.scope).toBe(scopeFor(true))
      if (origin.startsWith('http://localhost')) expect(new URL(metadata.client_id).searchParams.get('scope')).toBe(scopeFor(true))
    }
  })

  it("is the scope the worker looks for in a session's grant", () => {
    const worker = readFileSync(new URL('../../src/elm/Worker.elm', import.meta.url), 'utf8')
    expect(worker).toContain(`spacesScope =\n    "${spacesScope}"`)
  })
})
