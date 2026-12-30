// Token refresh preserves this identity. Even a new login for the same DID changes it.
export type Login = Readonly<{ did: string; id: string }>

export function sameLogin(a: Login, b: Login | undefined): boolean {
  return a.id === b?.id && a.did === b.did
}

// Account changes take the exclusive lock across the OAuth callback or sign-out and
// its cleanup. A chunk write holds a shared lock from its last owner check to close.
// No holder of the database writer queue needs this lock.
const lock = 'atdrive-login'

export function changingLogin<T>(action: () => Promise<T>): Promise<T> {
  return navigator.locks.request(lock, { mode: 'exclusive' }, action)
}

export function duringLogin<T>(action: () => Promise<T>): Promise<T> {
  return navigator.locks.request(lock, { mode: 'shared' }, action)
}
