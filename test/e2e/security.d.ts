// What the checks read of Playwright's objects, as plain types with no import: this file
// sits in shared/, outside the front end's folder, where @playwright/test cannot be
// resolved. Playwright's Page, Response, APIResponse and cookies have these members, so
// they pass as they are.

/** What responseProblems reads of a `Response` or an `APIResponse`. */
export interface CheckedResponse {
  url(): string
  status(): number
  headersArray():
    Promise<Array<{ name: string; value: string }>> | Array<{ name: string; value: string }>
  text(): Promise<string>
  fromServiceWorker?(): boolean
}

/** What cookieProblems reads of a cookie from `context.cookies()`. */
export interface CheckedCookie {
  name: string
  httpOnly: boolean
  sameSite: 'Strict' | 'Lax' | 'None'
}

/** What watchSecurity uses of a `Page`. */
export interface WatchedPage {
  on(event: 'response', listener: (response: CheckedResponse) => unknown): unknown
  context(): { cookies(urls?: string | string[]): Promise<CheckedCookie[]> }
}

/** The names of the rules, as each problem line starts and `skip` takes them. */
export type SecurityRule =
  | 'csp'
  | 'csp-default-src'
  | 'csp-frame-ancestors'
  | 'csp-unsafe'
  | 'nosniff'
  | 'referrer-policy'
  | 'version-header'
  | 'error-detail'
  | 'private-address'
  | 'cookie-httponly'
  | 'cookie-samesite'

export interface SecurityOptions {
  /** Rules passed over, each with the reason the project can't meet it. */
  skip?: Partial<Record<SecurityRule, string>>
  /** Cookies the page's own script reads, so they can't be HttpOnly, each with the reason. */
  scriptCookies?: Record<string, string>
}

export declare const RULES: SecurityRule[]

export declare function responseProblems(
  response: CheckedResponse,
  options?: SecurityOptions,
): Promise<string[]>

export declare function cookieProblems(
  cookies: CheckedCookie[],
  options?: SecurityOptions,
): string[]

export declare function watchSecurity(
  page: WatchedPage,
  options: SecurityOptions & { origin: string | undefined },
): { problems: () => Promise<string[]> }
