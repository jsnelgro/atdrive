// Releases (#105): release.json's form, what it may list, and the CSP the build and the service
// worker send.

import { describe, expect, it } from 'vitest'
import { contentSecurityPolicy } from '../../src/ts/csp.ts'
import { contentType, decodeRelease, encodeRelease, isPerHost, type Release, sha256Hex } from '../../src/ts/release/manifest.ts'

const hash = 'a'.repeat(64)
const release: Release = { app: 'atdrive-web', version: '0.7.0', commit: 'abc', files: { '/sw.js': hash, '/index.html': hash } }

describe('release.json', () => {
  it('is written the same way whatever order the files came in, so builds are reproducible', async () => {
    const reordered: Release = { ...release, files: { '/index.html': hash, '/sw.js': hash } }
    expect(await sha256Hex(encodeRelease(release))).toBe(await sha256Hex(encodeRelease(reordered)))
    expect(Object.keys(decodeRelease(encodeRelease(release))!.files)).toEqual(['/index.html', '/sw.js'])
  })

  it('reads back what it wrote', () => {
    expect(decodeRelease(encodeRelease(release))).toEqual({ ...release, files: { '/index.html': hash, '/sw.js': hash } })
  })

  const bad = (r: unknown) => decodeRelease(new TextEncoder().encode(JSON.stringify(r)))

  it('refuses one that would serve a per-host file or leave its folder', () => {
    expect(bad({ ...release, files: { ...release.files, '/client-metadata.json': hash } })).toBeUndefined()
    expect(bad({ ...release, files: { ...release.files, '/.well-known/apple-app-site-association': hash } })).toBeUndefined()
    expect(bad({ ...release, files: { ...release.files, '/release.json': hash } })).toBeUndefined()
    expect(bad({ ...release, files: { ...release.files, '/../x.js': hash } })).toBeUndefined()
    expect(bad({ ...release, files: { ...release.files, 'x.js': hash } })).toBeUndefined()
  })

  it('refuses one without a page, or with hashes that aren\'t SHA-256', () => {
    expect(bad({ ...release, files: { '/sw.js': hash } })).toBeUndefined()
    expect(bad({ ...release, files: { ...release.files, '/a.js': 'AA' } })).toBeUndefined()
    expect(bad({ ...release, app: 'other' })).toBeUndefined()
    expect(decodeRelease(new TextEncoder().encode('<html>'))).toBeUndefined()
  })

  it('leaves out what every host serves its own way', () => {
    for (const path of ['/client-metadata.json', '/client-metadata.template.json', '/_headers', '/.well-known/x']) expect(isPerHost(path)).toBe(true)
    for (const path of ['/index.html', '/sw.js', '/assets/main-abc.js']) expect(isPerHost(path)).toBe(false)
  })

  it('serves every script as JavaScript, pdf.js\'s module worker (.mjs) too, and wasm as wasm', () => {
    expect(contentType('/assets/main-abc.js')).toMatch(/^text\/javascript/)
    expect(contentType('/assets/pdf.worker.min-abc.mjs')).toMatch(/^text\/javascript/)
    expect(contentType('/pdfjs/openjpeg.wasm')).toBe('application/wasm')
  })
})

describe('the CSP', () => {
  const directives = (csp: string) => new Map(csp.split('; ').map((d) => [d.split(' ')[0]!, d.split(' ').slice(1)]))

  it('runs only this origin\'s scripts: nothing inline, no eval, no other origin', () => {
    const csp = directives(contentSecurityPolicy())
    expect(csp.get('default-src')).toEqual(["'none'"])
    expect(csp.get('script-src')).toEqual(["'self'", "'wasm-unsafe-eval'"])
    expect(csp.get('worker-src')).toEqual(["'self'"])
    expect(csp.get('style-src')).toEqual(["'self'"])
    expect(csp.get('require-trusted-types-for')).toEqual(["'script'"])
  })

  it('reaches PDSes anywhere, over https only unless testing locally', () => {
    expect(directives(contentSecurityPolicy()).get('connect-src')).toEqual(["'self'", 'https:'])
    expect(directives(contentSecurityPolicy({ allowHttp: true })).get('connect-src')).toEqual(["'self'", 'https:', 'http:'])
  })

  it('says frame-ancestors only in a header, where it counts', () => {
    expect(directives(contentSecurityPolicy()).has('frame-ancestors')).toBe(false)
    expect(directives(contentSecurityPolicy({ header: true })).get('frame-ancestors')).toEqual(["'none'"])
  })
})

describe('client-metadata.template.json', () => {
  it('becomes the host\'s own metadata by putting its origin in place of the placeholder, as configure.sh does', async () => {
    const { clientMetadata } = await import('../../src/ts/oauthMetadata.ts')
    const { placeholderOrigin } = await import('../../vite/hosting.ts')
    const template = JSON.stringify(clientMetadata(placeholderOrigin), null, 2)
    for (const origin of ['https://my.atdrive.app', 'https://drive.example.com:8443']) {
      expect(JSON.parse(template.replaceAll(placeholderOrigin, origin))).toEqual(clientMetadata(origin))
    }
  })
})
