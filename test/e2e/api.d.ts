// The attack on an API (api.js), as plain types with no import, as security.d.ts is.

/** The rules a problem line starts with and `allow` names. */
export type ApiRule =
  | 'not_a_server_error'
  | 'ignored_auth'
  | 'use_after_free'
  | 'response_schema_conformance'
  | 'content_type_conformance'
  | 'negative_data_rejection'
  | 'object_level_authorization'
  | 'not-tried'
  | 'signed-out'
  | 'turned-away'
  | 'version-header'
  | 'error-detail'
  | 'private-address'
  | 'nosniff'

export declare const API_RULES: ApiRule[]

/** A problem that is right as it is. */
export interface AllowedProblem {
  rule: ApiRule
  /** The operation, as `GET /notes`; `Stateful tests` for one found over several, one after another; `*` for all. */
  operation: string
  reason: string
}

export interface AttackOptions {
  /** The OpenAPI document's file. */
  spec: string
  /** The API on this machine, with the document's base path: `http://localhost:8155/api/v1`. */
  url: string
  /**
   * Who asks: each user's name, with the headers that sign them in (a session's cookie, its
   * CSRF token); none for a visitor. All attack at once.
   */
  users?: Record<string, Record<string, string>>
  /**
   * What every request carries, a visitor's too: what a browser sends by itself and the API
   * checks before the sign-in, such as `Origin` on a write. In a user's own headers it would
   * count as signing them in, and be left out where the check on that sends none.
   */
  headers?: Record<string, string>
  /** Two or more users who may not read each other's objects. */
  peers?: string[]
  /**
   * Values most requests give a parameter, by its place and name: `{ 'path.shopId': ['7'] }`,
   * for what the API has no operation to make, so no made-up value finds.
   */
  knownValues?: Record<string, (string | number)[]>
  /**
   * The server reads a null in an optional field, and an optional value in the address with
   * nothing in it (`?from=`), as left out, as Go's Huma does, so neither is input the
   * document rules out.
   */
  emptyIsLeftOut?: boolean
  /** The names of cookies that differ from the document's on a local server, by the document's. */
  cookies?: Record<string, string>
  /** Operations that end or replace the session they are asked in, left to those not signed in. */
  endsSession?: string[]
  /** Operations nobody tries, each with the reason. */
  leaveOut?: Record<string, string>
  /** Problems to pass over. */
  allow?: AllowedProblem[]
  /**
   * How long each user sends requests at random; 30 unless given. The list made for the
   * operations goes first, the whole of it, and isn't in this.
   */
  seconds?: number
  /** The longest that list may take before the run gives up, a problem in itself; 180 unless given. */
  listSeconds?: number
  /** How many requests each user has under way at once; 4 unless given. */
  workers?: number
  /** Where the made-up input starts from; the same one makes the same input. */
  seed?: number
  /** Where the account of the run goes; the console unless given. */
  log?: (line: string) => void
}

/** The document with its answers' schemas closed to fields they don't list. */
export declare function closeAnswers<T extends object>(document: T): T

/** The document, its answers closed, with each request as a server takes it. */
export declare function openRequests<T extends object>(document: T, emptyIsLeftOut: boolean): T

/** Attacks the API and returns its problems, none when it stood up to it. */
export declare function attackApi(options: AttackOptions): Promise<string[]>
