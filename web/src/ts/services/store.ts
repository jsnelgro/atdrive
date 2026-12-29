// The local database, for Elm: every function runs on the database wherever it's open (this
// tab's worker, or the one that owns it, `store/db.ts`). What's kept and when is Elm's to decide.

import type { Handlers } from '../../../generated/ts/services.ts'
import { duringLogin } from '../login.ts'
import { announce, call, clearForLogout, isLeader, wantSync } from '../store/db.ts'
import { activeLogin } from './auth.ts'
import { enableCache } from './cache.ts'

export const storeHandlers: Pick<
  Handlers,
  | 'store:open'
  | 'store:role'
  | 'store:spaces'
  | 'store:saveSpace'
  | 'store:forgetSpace'
  | 'store:get'
  | 'store:put'
  | 'store:pins'
  | 'store:setPin'
  | 'store:indexNames'
  | 'store:search'
  | 'store:announce'
  | 'store:wantSync'
> = {
  'store:open': guard(async ({ account }) => {
    enableCache(false)
    const owner = activeLogin()
    if (owner?.did !== account) throw new Error('The login changed. Reopen the drive.')
    await duringLogin(() => call('open', { account, login: owner.id }))
    enableCache(true)
  }),
  'store:role': () => ({ leader: isLeader() }),
  'store:spaces': guard(() => call('spaces', undefined)),
  'store:saveSpace': guard((args) => call('saveSpace', args)),
  'store:forgetSpace': guard((args) => call('forgetSpace', args)),
  'store:get': guard((args) => call('get', args)),
  'store:put': guard((args) => call('put', args)),
  'store:pins': guard(() => call('pins', undefined)),
  'store:setPin': guard((args) => call('setPin', args)),
  'store:indexNames': guard((args) => call('indexNames', args)),
  'store:search': guard((args) => call('search', args)),
  'store:announce': ({ event }) => announce(event),
  'store:wantSync': ({ account }) => wantSync(account),
}

/** A call whose failure Elm hears as an error it handles (the database may not be there). */
export function guard<A, R>(f: (args: A) => Promise<R>): (args: A) => Promise<R | { error: { message: string } }> {
  return async (args) => {
    try {
      return await f(args)
    } catch (e) {
      return { error: { message: e instanceof Error ? e.message : String(e) } }
    }
  }
}

/** Signing `account` out (`null` if no one is signed in): everything kept goes, and caching stops. */
export async function wipeStore(account: string | null): Promise<void> {
  enableCache(false)
  await clearForLogout(account)
}
