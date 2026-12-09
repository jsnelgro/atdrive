// Generates, from `web/services/*.json` (the language is in schema.ts):
// - an Elm module per service (`Service.<Name>`): its types, decoders, encoders, and one
//   `ConcurrentTask` per function;
// - one TypeScript module (`generated/ts/services.ts`): the same types, and the `Handlers` the
//   worker registers, so a missing or mistyped handler fails `tsc`.

import { type Fn, type Properties, type Service, type Type, camel, isProperties, pascal } from './schema.ts'

type Named = { name: string; type: Type; description?: string }

/** Every named type of a service: its definitions, then each function's args and results. */
function namedTypes(service: Service): Named[] {
  const named: Named[] = Object.entries(service.definitions ?? {}).map(([name, type]) => ({
    name,
    type,
    description: type.description,
  }))
  for (const [fname, fn] of Object.entries(service.functions)) {
    named.push({ name: `${pascal(fname)}Args`, type: fn.args })
    if (isProperties(fn.returns)) named.push({ name: `${pascal(fname)}Result`, type: fn.returns })
    if (fn.errors && !('ref' in fn.errors)) named.push({ name: `${pascal(fname)}Error`, type: fn.errors })
  }
  return named
}

const returnsType = (fname: string, fn: Fn): Type => (isProperties(fn.returns) ? { ref: `${pascal(fname)}Result` } : fn.returns)
const errorsType = (fname: string, fn: Fn): Type | undefined =>
  fn.errors && ('ref' in fn.errors ? fn.errors : { ref: `${pascal(fname)}Error` })

// MARK: Elm

/** How a ref is written in Elm: `Name` here, `Service.Common.Name` for `common.Name`. */
function elmRef(ref: string, what: 'type' | 'decoder' | 'encode') {
  const [module, name] = ref.includes('.') ? [`Service.${pascal(ref.split('.')[0]!)}.`, ref.split('.')[1]!] : ['', ref]
  if (what === 'type') return module + name
  if (what === 'decoder') return module + camel(name) + 'Decoder'
  return module + 'encode' + name
}

function elmType(t: Type): string {
  const inner = (() => {
    if ('type' in t)
      return { string: 'String', boolean: 'Bool', int: 'Int', float: 'Float', json: 'Encode.Value', unit: '()' }[t.type]
    if ('elements' in t) return `List ${paren(elmType(t.elements))}`
    if ('values' in t) return `Dict String ${paren(elmType(t.values))}`
    if ('ref' in t) return elmRef(t.ref, 'type')
    throw new Error(`an inline record or custom type must be named: ${JSON.stringify(t)}`)
  })()
  return t.nullable ? `Maybe ${paren(inner)}` : inner
}

const paren = (s: string) => (s.includes(' ') && !s.startsWith('(') && !s.startsWith('{') ? `(${s})` : s)

function elmDecoder(t: Type): string {
  const inner = (() => {
    if ('type' in t)
      return {
        string: 'Decode.string',
        boolean: 'Decode.bool',
        int: 'Decode.int',
        float: 'Decode.float',
        json: 'Decode.value',
        unit: 'Decode.succeed ()',
      }[t.type]
    if ('elements' in t) return `Decode.list ${paren(elmDecoder(t.elements))}`
    if ('values' in t) return `Decode.dict ${paren(elmDecoder(t.values))}`
    if ('ref' in t) return elmRef(t.ref, 'decoder')
    throw new Error('unnamed')
  })()
  return t.nullable ? `Decode.nullable ${paren(inner)}` : inner
}

function elmEncoder(t: Type): string {
  const inner = (() => {
    if ('type' in t)
      return {
        string: 'Encode.string',
        boolean: 'Encode.bool',
        int: 'Encode.int',
        float: 'Encode.float',
        json: 'identity',
        unit: '(\\_ -> Encode.null)',
      }[t.type]
    if ('elements' in t) return `Encode.list ${paren(elmEncoder(t.elements))}`
    if ('values' in t) return `Encode.dict identity ${paren(elmEncoder(t.values))}`
    if ('ref' in t) return elmRef(t.ref, 'encode')
    throw new Error('unnamed')
  })()
  return t.nullable ? `Codec.encodeNullable ${paren(inner)}` : inner
}

type Field = { name: string; type: Type; optional: boolean }
const fieldsOf = (p: Properties): Field[] => [
  ...Object.entries(p.properties ?? {}).map(([name, type]) => ({ name, type, optional: false })),
  ...Object.entries(p.optionalProperties ?? {}).map(([name, type]) => ({ name, type, optional: true })),
]

const elmFieldType = (f: Field) => (f.optional ? `Maybe ${paren(elmType(f.type))}` : elmType(f.type))

function elmRecordType(fields: Field[]) {
  if (fields.length === 0) return '{}'
  return '{ ' + fields.map((f) => `${f.name} : ${elmFieldType(f)}`).join('\n    , ') + '\n    }'
}

/** A decoder building a record of `fields` with `construct` (a constructor or lambda). */
function elmRecordDecoder(fields: Field[], construct: string, indent = '    ') {
  if (fields.length === 0) return `Decode.succeed ${construct}`
  const lines = fields.map((f) =>
    f.optional
      ? `|> Codec.andMap (Codec.optionalField "${f.name}" ${paren(elmDecoder(f.type))})`
      : `|> Codec.andMap (Decode.field "${f.name}" ${paren(elmDecoder(f.type))})`,
  )
  return `Decode.succeed ${construct}\n${indent}    ` + lines.join(`\n${indent}    `)
}

function elmRecordEncoder(fields: Field[], value: string, extra: string[] = []) {
  const required = fields.filter((f) => !f.optional)
  const optional = fields.filter((f) => f.optional)
  const req = [...extra, ...required.map((f) => `( "${f.name}", ${paren(elmEncoder(f.type))} ${value}.${f.name} )`)]
  const opt = optional.map((f) => `Codec.optionalPair "${f.name}" ${paren(elmEncoder(f.type))} ${value}.${f.name}`)
  const list = '[ ' + req.join('\n        , ') + (req.length ? '\n        ' : '') + ']'
  if (opt.length === 0) return `Encode.object\n        ${list}`
  return `Encode.object\n        (${list}\n            ++ List.filterMap Basics.identity\n                [ ${opt.join('\n                , ')}\n                ]\n        )`
}

const lambda = (fields: Field[]) =>
  fields.length === 0 ? '{}' : `(\\${fields.map((_, i) => `a${i}`).join(' ')} -> { ${fields.map((f, i) => `${f.name} = a${i}`).join(', ')} })`

function elmNamed({ name, type, description }: Named): string {
  const doc = description ? `{-| ${description}\n-}\n` : ''
  const lname = camel(name)
  if ('enum' in type) {
    const ctors = type.enum.map(pascal)
    return `${doc}type ${name}\n    = ${ctors.join('\n    | ')}


${lname}Decoder : Decoder ${name}
${lname}Decoder =
    Decode.string
        |> Decode.andThen
            (\\tag ->
                case tag of
${type.enum.map((v) => `                    "${v}" ->\n                        Decode.succeed ${pascal(v)}\n`).join('\n')}
                    _ ->
                        Decode.fail ("unknown ${name}: " ++ tag)
            )


encode${name} : ${name} -> Encode.Value
encode${name} value =
    Encode.string
        (case value of
${type.enum.map((v) => `            ${pascal(v)} ->\n                "${v}"\n`).join('\n')}
        )
`
  }
  if ('discriminator' in type) {
    const tag = type.discriminator
    const cases = Object.entries(type.mapping).map(([t, props]) => ({ t, fields: fieldsOf(props) }))
    const ctor = (c: { t: string; fields: Field[] }) =>
      c.fields.length === 0 ? pascal(c.t) : `${pascal(c.t)} ${elmRecordType(c.fields).replace(/\n    /g, ' ')}`
    return `${doc}type ${name}\n    = ${cases.map(ctor).join('\n    | ')}


${lname}Decoder : Decoder ${name}
${lname}Decoder =
    Decode.field "${tag}" Decode.string
        |> Decode.andThen
            (\\tag ->
                case tag of
${cases
  .map(
    (c) =>
      `                    "${c.t}" ->\n                        ${
        c.fields.length === 0
          ? `Decode.succeed ${pascal(c.t)}`
          : `Decode.map ${pascal(c.t)}\n                            (${elmRecordDecoder(c.fields, lambda(c.fields), '                            ')})`
      }\n`,
  )
  .join('\n')}
                    _ ->
                        Decode.fail ("unknown ${name}: " ++ tag)
            )


encode${name} : ${name} -> Encode.Value
encode${name} value =
    case value of
${cases
  .map(
    (c) =>
      `        ${pascal(c.t)}${c.fields.length ? ' data' : ''} ->\n            ${elmRecordEncoder(c.fields, 'data', [`( "${tag}", Encode.string "${c.t}" )`]).replace(/\n/g, '\n    ')}\n`,
  )
  .join('\n')}`
  }
  if (isProperties(type)) {
    const fields = fieldsOf(type)
    return `${doc}type alias ${name} =\n    ${elmRecordType(fields)}


${lname}Decoder : Decoder ${name}
${lname}Decoder =
    ${elmRecordDecoder(fields, fields.length ? name : '{}')}


encode${name} : ${name} -> Encode.Value
encode${name} ${fields.length ? 'value' : '_'} =
    ${elmRecordEncoder(fields, 'value')}
`
  }
  return `${doc}type alias ${name} =\n    ${elmType(type)}


${lname}Decoder : Decoder ${name}
${lname}Decoder =
    ${elmDecoder(type)}


encode${name} : ${name} -> Encode.Value
encode${name} =
    ${elmEncoder(type)}
`
}

function elmFunction(service: Service, fname: string, fn: Fn): string {
  const args = `${pascal(fname)}Args`
  const ret = returnsType(fname, fn)
  const err = errorsType(fname, fn)
  const doc = fn.description ? `{-| ${fn.description}\n-}\n` : ''
  const isUnit = 'type' in ret && ret.type === 'unit'
  return `${doc}${fname} : ${args} -> ConcurrentTask ${err ? paren(elmType(err)) : 'x'} ${paren(elmType(ret))}
${fname} args =
    ConcurrentTask.define
        { function = "${service.service}:${fname}"
        , expect = ${isUnit ? 'ConcurrentTask.expectWhatever' : `ConcurrentTask.expectJson ${paren(elmDecoder(ret))}`}
        , errors = ${err ? `ConcurrentTask.expectErrors ${paren(elmDecoder(err))}` : 'ConcurrentTask.expectNoErrors'}
        , args = encode${args} args
        }
`
}

export function elmModule(service: Service): string {
  const name = `Service.${pascal(service.service)}`
  const named = namedTypes(service)
  // Elm constructors share one namespace per module: two types can't both have `Malformed`.
  const constructors = new Map<string, string>()
  for (const n of named) {
    const ctors =
      'enum' in n.type
        ? n.type.enum
        : 'discriminator' in n.type
          ? Object.keys(n.type.mapping)
          : []
    for (const c of ctors.map(pascal)) {
      const other = constructors.get(c)
      if (other) throw new Error(`${service.service}: ${n.name} and ${other} both have the case ${c}; rename one`)
      constructors.set(c, n.name)
    }
  }
  const exposing = [
    ...named.flatMap((n) => [
      'enum' in n.type || 'discriminator' in n.type ? `${n.name}(..)` : n.name,
      `${camel(n.name)}Decoder`,
      `encode${n.name}`,
    ]),
    ...Object.keys(service.functions),
  ]
  const usesCommon = JSON.stringify(service).includes('"common.')
  return `module ${name} exposing
    ( ${exposing.join('\n    , ')}
    )

{-| Generated from web/services/${service.service}.json by web/codegen: don't edit.${service.description ? `\n\n${service.description}` : ''}
-}

import Codec
import ConcurrentTask exposing (ConcurrentTask)
import Dict exposing (Dict)
import Json.Decode as Decode exposing (Decoder)
import Json.Encode as Encode
${usesCommon && service.service !== 'common' ? 'import Service.Common\n' : ''}

${named.map(elmNamed).join('\n\n')}

${Object.entries(service.functions)
  .map(([f, fn]) => elmFunction(service, f, fn))
  .join('\n\n')}
`
    .replace(/\n{4,}/g, '\n\n\n')
    .replace(/[ \t]+\n/g, '\n')
}

// MARK: TypeScript

function tsType(t: Type, prefix: string): string {
  const inner = (() => {
    if ('type' in t)
      return { string: 'string', boolean: 'boolean', int: 'number', float: 'number', json: 'unknown', unit: 'void' }[t.type]
    if ('elements' in t) return `readonly ${paren(tsType(t.elements, prefix))}[]`
    if ('values' in t) return `Readonly<Record<string, ${tsType(t.values, prefix)}>>`
    if ('ref' in t) return t.ref.includes('.') ? `${pascal(t.ref.split('.')[0]!)}${t.ref.split('.')[1]}` : prefix + t.ref
    throw new Error('unnamed')
  })()
  return t.nullable ? `${inner} | null` : inner
}

function tsFields(fields: Field[], prefix: string) {
  return fields.map((f) => `  readonly ${f.name}${f.optional ? '?' : ''}: ${tsType(f.type, prefix)}`).join('\n')
}

function tsNamed({ name, type, description }: Named, prefix: string): string {
  const doc = description ? `/** ${description} */\n` : ''
  if ('enum' in type) return `${doc}export type ${prefix}${name} = ${type.enum.map((v) => JSON.stringify(v)).join(' | ')}`
  if ('discriminator' in type)
    return `${doc}export type ${prefix}${name} =\n${Object.entries(type.mapping)
      .map(([t, p]) => `  | { readonly ${type.discriminator}: ${JSON.stringify(t)}${fieldsOf(p).length ? '\n' + tsFields(fieldsOf(p), prefix).replace(/^/gm, '    ') + '\n   ' : ''} }`)
      .join('\n')}`
  if (isProperties(type)) return `${doc}export type ${prefix}${name} = {\n${tsFields(fieldsOf(type), prefix)}\n}`
  return `${doc}export type ${prefix}${name} = ${tsType(type, prefix)}`
}

export function tsModule(services: Service[]): string {
  const parts: string[] = [
    '// Generated from web/services/*.json by web/codegen: don\'t edit.',
    '// Types are prefixed with their service (SpaceConnectArgs); `Handlers` is every function.',
    '',
    '/** What a handler returns: its result, or the error its Elm task fails with. */',
    'export type Outcome<T, E> = T | { readonly error: E }',
    '',
  ]
  const handlers: string[] = []
  for (const service of services) {
    const prefix = pascal(service.service)
    for (const n of namedTypes(service)) parts.push(tsNamed(n, prefix), '')
    for (const [fname, fn] of Object.entries(service.functions)) {
      const ret = tsType(returnsType(fname, fn), prefix)
      const err = errorsType(fname, fn)
      const out = err ? `Outcome<${ret}, ${tsType(err, prefix)}>` : ret
      const doc = fn.description ? `  /** ${fn.description} */\n` : ''
      handlers.push(`${doc}  readonly "${service.service}:${fname}": (args: ${prefix}${pascal(fname)}Args) => Promise<${out}> | ${out}`)
    }
  }
  parts.push('/** Every service function, by the name its Elm task calls. */', 'export type Handlers = {', ...handlers, '}', '')
  return parts.join('\n')
}
