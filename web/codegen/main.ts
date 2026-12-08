// `npm run gen`: writes web/generated/ (git ignores it) from web/services/*.json and lexicons/.

import { mkdirSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { elmLexiconModule } from './lexicons.ts'
import type { Service } from './schema.ts'
import { pascal } from './schema.ts'
import { elmModule, tsModule } from './services.ts'

const web = join(dirname(fileURLToPath(import.meta.url)), '..')
const out = join(web, 'generated')
rmSync(out, { recursive: true, force: true })

const write = (path: string, text: string) => {
  mkdirSync(dirname(path), { recursive: true })
  writeFileSync(path, text)
}

const services: Service[] = readdirSync(join(web, 'services'))
  .filter((f) => f.endsWith('.json'))
  .sort()
  .map((f) => JSON.parse(readFileSync(join(web, 'services', f), 'utf8')) as Service)
for (const service of services) {
  write(join(out, 'elm', 'Service', `${pascal(service.service)}.elm`), elmModule(service))
}
write(join(out, 'ts', 'services.ts'), tsModule(services))

const lexicons = join(web, '..', 'lexicons', 'app', 'atdrive')
for (const file of readdirSync(lexicons).filter((f) => f.endsWith('.json'))) {
  const lex = JSON.parse(readFileSync(join(lexicons, file), 'utf8'))
  const text = elmLexiconModule(lex)
  if (text) write(join(out, 'elm', 'Lexicon', `${pascal(lex.id.split('.').pop())}.elm`), text)
}
console.log(`generated ${services.length} services and the lexicons into web/generated/`)
