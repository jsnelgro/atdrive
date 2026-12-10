// `Sql` (ops.ts) over a SQLite database of `@sqlite.org/sqlite-wasm`'s: the one in OPFS (db.ts)
// and the tests' in memory run the same code.

import type { Sql } from './ops.ts'

/** The few methods of an `oo1.DB` used here. */
type Db = {
  exec(options: { sql: string; bind?: never }): unknown
  selectObjects(sql: string, bind?: never): unknown[]
  transaction<T>(f: () => T): T
  prepare(sql: string): { bind(values: never): unknown; stepReset(): unknown; finalize(): unknown }
}

export function sqlOf(db: Db): Sql {
  return {
    run: (s, bind) => void db.exec({ sql: s, bind: bind as never }),
    all: <T>(s: string, bind?: unknown[]) => db.selectObjects(s, bind as never) as T[],
    // One statement, prepared once: `run` prepares it for each row, which for a repo of 50,000
    // records took most of the time saving it.
    each: (s, rows) => {
      const statement = db.prepare(s)
      try {
        for (const row of rows) {
          statement.bind(row as never)
          statement.stepReset()
        }
      } finally {
        statement.finalize()
      }
    },
    transaction: <T>(f: () => T) => db.transaction(() => f()),
  }
}
