// The schema language of `web/services/*.json`: a subset of JSON Type Definition (RFC 8927)
// that maps cleanly to both Elm and TypeScript. Each service is one file:
//
//   {
//     "service": "space",                       // Elm module Service.Space, functions "space:<name>"
//     "description": "...",
//     "definitions": { "Name": <type>, ... },   // named types, usable with {"ref": "Name"}
//     "functions": {
//       "connect": {
//         "description": "...",
//         "args": <properties>,                 // always an object: Elm record ConnectArgs
//         "returns": <type>,                    // a properties type is named ConnectResult
//         "errors": <type>                      // optional: the error the Elm task fails with
//       }
//     }
//   }
//
// Types:
//   {"type": "string" | "boolean" | "int" | "float" | "json" | "unit"}
//   {"elements": <type>}                         List a / readonly a[]
//   {"values": <type>}                           Dict String a / Record<string, a>
//   {"ref": "Name"}                              a definition of this service, or "common.Name"
//   {"properties": {...}, "optionalProperties": {...}}    a record (definitions and args only)
//   {"enum": ["a", "b"]}                         a custom type without data (definitions only)
//   {"discriminator": "kind", "mapping": {"tag": <properties>}}   a custom type with data
//                                                (definitions only)
//   any type can add "nullable": true            Maybe a / a | null
//
// Records and custom types must be named (a definition, or a function's args/returns), so every
// Elm type has a name and a decoder.

export type Type =
  | { type: 'string' | 'boolean' | 'int' | 'float' | 'json' | 'unit'; nullable?: boolean }
  | { elements: Type; nullable?: boolean }
  | { values: Type; nullable?: boolean }
  | { ref: string; nullable?: boolean }
  | Properties
  | { enum: string[]; nullable?: boolean }
  | { discriminator: string; mapping: Record<string, Properties>; nullable?: boolean }

export type Properties = {
  properties?: Record<string, Type>
  optionalProperties?: Record<string, Type>
  nullable?: boolean
  description?: string
}

export type Fn = { description?: string; args: Properties; returns: Type; errors?: Type }

export type Service = {
  service: string
  description?: string
  definitions?: Record<string, Type & { description?: string }>
  functions: Record<string, Fn>
}

export const isProperties = (t: Type): t is Properties =>
  'properties' in t || 'optionalProperties' in t || Object.keys(t).every((k) => k === 'nullable' || k === 'description')

export const pascal = (s: string) => s.charAt(0).toUpperCase() + s.slice(1)
export const camel = (s: string) => s.charAt(0).toLowerCase() + s.slice(1)
