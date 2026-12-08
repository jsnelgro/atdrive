// HTTP to atproto services: XRPC calls, and their errors as the services report them.

import type { SpaceError } from '../../../generated/ts/services.ts'

/** An XRPC error response: its status and, if the body says, the error's name and message. */
export class XrpcError extends Error {
  constructor(
    readonly status: number,
    readonly error: string | undefined,
    message: string,
  ) {
    super(message)
  }
}

/** The request never got an answer (offline, refused, blocked by CORS). */
export class NetworkError extends Error {}

export type Call = {
  params?: Record<string, string>
  body?: unknown
  headers?: Record<string, string>
}

export async function xrpc(service: string, method: string, { params, body, headers }: Call = {}): Promise<Response> {
  const url = new URL(`/xrpc/${method}`, service)
  for (const [k, v] of Object.entries(params ?? {})) url.searchParams.set(k, v)
  let response: Response
  try {
    response = await fetch(url, {
      method: body === undefined ? 'GET' : 'POST',
      headers: { ...(body === undefined ? {} : { 'content-type': 'application/json' }), ...headers },
      body: body === undefined ? undefined : JSON.stringify(body),
    })
  } catch (e) {
    throw new NetworkError(`couldn't reach ${url.host}: ${e instanceof Error ? e.message : e}`)
  }
  if (!response.ok) {
    let error: string | undefined
    let message = `${method} answered ${response.status}`
    try {
      const json = (await response.json()) as { error?: string; message?: string }
      error = json.error
      if (json.message) message = json.message
      else if (json.error) message = json.error
    } catch {
      // Not JSON: the status says it.
    }
    throw new XrpcError(response.status, error, message)
  }
  return response
}

/** What an error says about a space (`SpaceAccessProblem` in the Swift client). */
export function spaceError(e: unknown): SpaceError {
  if (e instanceof XrpcError) {
    switch (e.error) {
      case 'SpaceNotFound':
      case 'RepoNotFound':
      case 'AccountNotAuthorized':
      case 'NotAuthorized':
      case 'InvalidDelegationToken':
        return { kind: 'notShared' }
      case 'SpaceDeleted':
        return { kind: 'deleted' }
      case 'RepoTakendown':
      case 'RepoDeactivated':
      case 'RepoSuspended':
        return { kind: 'suspended', reason: e.error }
      case 'AppNotAuthorized':
        return { kind: 'appNotAllowed' }
    }
    return { kind: 'failed', message: e.message, status: e.status, ...(e.error ? { error: e.error } : {}) }
  }
  if (e instanceof NetworkError) return { kind: 'network', message: e.message }
  // The reference library's verification errors (SpaceMacError, SpaceRepoVerificationError).
  if (e instanceof Error && /Space\w*Error/.test(e.name || e.constructor.name))
    return { kind: 'unverified', message: e.message }
  return { kind: 'failed', message: e instanceof Error ? e.message : String(e) }
}

/** Errors that mean the credential wasn't taken, so a new one may help (`isCredentialRefused`). */
export function isCredentialRefused(e: unknown): boolean {
  return (
    e instanceof XrpcError &&
    (e.status === 401 ||
      [
        'MissingJwt',
        'BadJwt',
        'BadJwtIss',
        'BadJwtSub',
        'JwtExpired',
        'BadSpaceSignature',
        'BadSpaceAudience',
        'CredentialRevoked',
        'InvalidCredential',
        'ExpiredCredential',
        'InvalidToken',
        'ExpiredToken',
      ].includes(e.error ?? ''))
  )
}
