// Generates an Elm module per lexicon in `lexicons/app/atdrive/` (`Lexicon.Node` for
// `app.atdrive.node`): a type alias for each object def (the record is named after the module),
// with a decoder and an encoder for the atproto JSON form. Fields not listed as required are
// `Maybe`, as the lexicons are written for records that may be sealed.

import { camel, pascal } from './schema.ts'

type LexType = {
  type: string
  format?: string
  items?: LexType
  ref?: string
  refs?: string[]
  properties?: Record<string, LexType>
  required?: string[]
  record?: LexType
  description?: string
}
type Lexicon = { id: string; defs: Record<string, LexType> }

const moduleOf = (nsid: string) => `Lexicon.${pascal(nsid.split('.').pop()!)}`

/** The Elm name of a def: the record (`main`) is the module's last segment, the rest by name. */
const defName = (nsid: string, def: string) => (def === 'main' ? pascal(nsid.split('.').pop()!) : pascal(def))

function refParts(ref: string, nsid: string): { module: string; name: string } {
  const [target, def] = ref.startsWith('#') ? [nsid, ref.slice(1)] : [ref.split('#')[0]!, ref.split('#')[1] ?? 'main']
  return { module: target === nsid ? '' : moduleOf(target) + '.', name: defName(target, def!) }
}

function elmType(t: LexType, nsid: string): string {
  switch (t.type) {
    case 'string':
      return 'String'
    case 'integer':
      return 'Int'
    case 'boolean':
      return 'Bool'
    case 'bytes':
      return 'Codec.Bytes'
    case 'blob':
      return 'Codec.Blob'
    case 'cid-link':
      return 'String'
    case 'unknown':
      return 'Encode.Value'
    case 'array':
      return `List ${wrap(elmType(t.items!, nsid))}`
    case 'ref': {
      const { module, name } = refParts(t.ref!, nsid)
      return module + name
    }
    default:
      throw new Error(`${nsid}: no Elm type for ${t.type}`)
  }
}

function elmDecoder(t: LexType, nsid: string): string {
  switch (t.type) {
    case 'string':
    case 'cid-link':
      return t.type === 'cid-link' ? 'Codec.cidLinkDecoder' : 'Decode.string'
    case 'integer':
      return 'Decode.int'
    case 'boolean':
      return 'Decode.bool'
    case 'bytes':
      return 'Codec.bytesDecoder'
    case 'blob':
      return 'Codec.blobDecoder'
    case 'unknown':
      return 'Decode.value'
    case 'array':
      return `Decode.list ${wrap(elmDecoder(t.items!, nsid))}`
    case 'ref': {
      const { module, name } = refParts(t.ref!, nsid)
      return module + camel(name) + 'Decoder'
    }
    default:
      throw new Error(`${nsid}: no decoder for ${t.type}`)
  }
}

function elmEncoder(t: LexType, nsid: string): string {
  switch (t.type) {
    case 'string':
      return 'Encode.string'
    case 'cid-link':
      return 'Codec.encodeCidLink'
    case 'integer':
      return 'Encode.int'
    case 'boolean':
      return 'Encode.bool'
    case 'bytes':
      return 'Codec.encodeBytes'
    case 'blob':
      return 'Codec.encodeBlob'
    case 'unknown':
      return 'identity'
    case 'array':
      return `Encode.list ${wrap(elmEncoder(t.items!, nsid))}`
    case 'ref': {
      const { module, name } = refParts(t.ref!, nsid)
      return module + 'encode' + name
    }
    default:
      throw new Error(`${nsid}: no encoder for ${t.type}`)
  }
}

const wrap = (s: string) => (s.includes(' ') ? `(${s})` : s)

function objectDef(nsid: string, def: string, obj: LexType, recordType?: string): string {
  const name = defName(nsid, def)
  const lname = camel(name)
  const required = new Set(obj.required ?? [])
  const fields = Object.entries(obj.properties ?? {}).map(([field, t]) => ({ field, t, optional: !required.has(field) }))
  const elmField = (f: (typeof fields)[number]) =>
    `${f.field} : ${f.optional ? `Maybe ${wrap(elmType(f.t, nsid))}` : elmType(f.t, nsid)}`
  const doc = obj.description ?? (def === 'main' ? `An \`${nsid}\` record.` : undefined)
  const decoderLines = fields.map((f) =>
    f.optional
      ? `|> Codec.andMap (Codec.optionalField "${f.field}" ${wrap(elmDecoder(f.t, nsid))})`
      : `|> Codec.andMap (Decode.field "${f.field}" ${wrap(elmDecoder(f.t, nsid))})`,
  )
  const req = fields
    .filter((f) => !f.optional)
    .map((f) => `( "${f.field}", ${wrap(elmEncoder(f.t, nsid))} value.${f.field} )`)
  if (recordType) req.unshift(`( "$type", Encode.string "${recordType}" )`)
  const opt = fields
    .filter((f) => f.optional)
    .map((f) => `Codec.optionalPair "${f.field}" ${wrap(elmEncoder(f.t, nsid))} value.${f.field}`)
  return `${doc ? `{-| ${doc.replace(/-}/g, '- }')}\n-}\n` : ''}type alias ${name} =
    { ${fields.map(elmField).join('\n    , ')}
    }


${lname}Decoder : Decoder ${name}
${lname}Decoder =
    Decode.succeed ${name}
        ${decoderLines.join('\n        ')}


encode${name} : ${name} -> Encode.Value
encode${name} value =
    Encode.object
        ([ ${req.join('\n         , ')}
         ]
            ++ List.filterMap identity
                [ ${opt.join('\n                , ')}
                ]
        )
`
}

export function elmLexiconModule(lex: Lexicon): string | undefined {
  const parts: string[] = []
  const exposing: string[] = []
  for (const [def, t] of Object.entries(lex.defs)) {
    const obj = t.type === 'record' ? t.record : t.type === 'object' ? t : undefined
    if (!obj) continue // spaces, tokens: nothing to decode
    const name = defName(lex.id, def)
    exposing.push(name, `${camel(name)}Decoder`, `encode${name}`)
    parts.push(objectDef(lex.id, def, { ...obj, description: t.description }, t.type === 'record' ? lex.id : undefined))
  }
  if (!parts.length) return undefined
  const imports = new Set<string>()
  JSON.stringify(lex).replace(/"ref":"([^"#][^"]*)"/g, (_, ref: string) => {
    imports.add(moduleOf(ref.split('#')[0]!))
    return ''
  })
  return `module ${moduleOf(lex.id)} exposing
    ( ${exposing.join('\n    , ')}
    )

{-| Generated from lexicons/${lex.id.replace(/\./g, '/')}.json by web/codegen: don't edit.
-}

import Codec
import Json.Decode as Decode exposing (Decoder)
import Json.Encode as Encode
${[...imports].map((m) => `import ${m}\n`).join('')}

${parts.join('\n\n')}`.replace(/[ \t]+\n/g, '\n')
}
