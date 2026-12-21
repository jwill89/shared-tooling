/**
 * A passive security check for the end-to-end suites: what each answer from the site sends
 * and shows, read as the specs go, without sending anything of its own. It holds every
 * page and API answer a spec sees to the headers standards/security.md asks for, and
 * looks for what a server shouldn't let out: its software's version, an error's detail,
 * an address on a private network, a cookie a script can read or another site can send.
 *
 *   // e2e/fixtures.ts, in a fixture every test uses
 *   import { watchSecurity } from '../../shared/test/e2e/security.js'
 *   security: [
 *     async ({ page, baseURL }, use) => {
 *       const watch = watchSecurity(page, { origin: baseURL })
 *       await use(undefined)
 *       expect(await watch.problems()).toEqual([])
 *     },
 *     { auto: true },
 *   ],
 *
 * Each problem is one line, `<rule>: <path> — <what is wrong>`, so a failed expect says
 * what to fix and where. A rule a project can't meet is passed over with `skip`, by its
 * name, with the reason at the call.
 */

/** Each rule, by the name a problem line starts with and `skip` takes. */
export const RULES = [
  'csp',
  'csp-default-src',
  'csp-frame-ancestors',
  'csp-unsafe',
  'nosniff',
  'referrer-policy',
  'version-header',
  'error-detail',
  'private-address',
  'cookie-httponly',
  'cookie-samesite',
]

/** Headers that name the server's software, whatever they say. */
const SOFTWARE_HEADERS = ['x-powered-by', 'x-aspnet-version', 'x-aspnetmvc-version']

/** What a server's error page or a stack trace looks like, in a body it sends. */
const ERROR_DETAIL = [
  // PHP's own messages, as HTML and as text.
  /<b>(?:Fatal error|Parse error|Warning|Notice|Deprecated)<\/b>:/,
  /\b(?:Fatal error|Parse error|Warning|Notice|Deprecated): .{0,300}? in \S+ on line \d+/,
  /Stack trace:\s*#0 /,
  // A Go panic, a Python traceback, ASP.NET's error page.
  /\bgoroutine \d+ \[[a-z ]+\]:/,
  /Traceback \(most recent call last\):/,
  /Server Error in '[^']*' Application/,
  // A source file on the server, by its absolute path, with a line number.
  /(?:\/(?:[\w.@+-]+\/)+|[A-Za-z]:\\(?:[\w.@+ -]+\\)+)[\w.@+-]+\.(?:php|go|py|cs|ts|js|mjs|vue)(?::\d+|\(\d+\)| on line \d+|:line \d+)/,
  // A framework's error as JSON, which names the file and line.
  /"file"\s*:\s*"(?:\/|[A-Za-z]:\\\\)[^"]+"\s*,\s*"line"\s*:\s*\d+/,
  // A database's own error.
  /SQLSTATE\[[0-9A-Z]{5}\]/,
  /\bno such (?:table|column): \w+/,
]

/** An IPv4 address on its own, not part of a longer run of digits and dots. */
const IPV4 = /(?<![\d.])(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})(?!\d|\.\d)/g

/** The longest a body may be for it to be read, in bytes. */
const LARGEST_BODY = 5 * 1024 * 1024

/** How long a body is waited for, in milliseconds. */
const BODY_WAIT = 10_000

/** Whether an address is in one of IPv4's private ranges. */
function isPrivate(a, b) {
  return a === 10 || (a === 172 && b >= 16 && b <= 31) || (a === 192 && b === 168)
}

/** The rules to pass over, checked: each a rule there is, each with its reason. */
function skipped(skip) {
  for (const [rule, reason] of Object.entries(skip)) {
    if (!RULES.includes(rule)) {
      throw new Error(`skip names '${rule}', which isn't one of the rules: ${RULES.join(', ')}.`)
    }
    if (typeof reason !== 'string' || reason.trim() === '') {
      throw new Error(`skip passes over '${rule}' without a reason; give it one.`)
    }
  }
  return new Set(Object.keys(skip))
}

/**
 * The policies a page's Content-Security-Policy headers set, each as its directives by
 * name; one header may hold several, separated by commas.
 */
function policies(values) {
  return values
    .flatMap((value) => value.split(','))
    .map(
      (policy) =>
        new Map(
          policy
            .split(';')
            .map((directive) => directive.trim().toLowerCase().split(/\s+/))
            .filter((parts) => parts[0] !== '')
            .map(([name = '', ...sources]) => [name, sources]),
        ),
    )
    .filter((policy) => policy.size > 0)
}

/** An answer's headers, by lower-cased name, each with every value it was sent with. */
async function headersOf(response) {
  const headers = new Map()
  for (const { name, value } of await response.headersArray()) {
    const key = name.toLowerCase()
    headers.set(key, [...(headers.get(key) ?? []), value])
  }
  return headers
}

/** Reads a body, or nothing when the browser no longer has it or it doesn't come in time. */
async function bodyOf(response) {
  let timer
  try {
    return await Promise.race([
      response.text(),
      new Promise((resolve) => {
        timer = setTimeout(() => resolve(''), BODY_WAIT)
      }),
    ])
  } catch {
    return ''
  } finally {
    clearTimeout(timer)
  }
}

/**
 * What is wrong with one answer from the site: a Playwright `Response` (from
 * `page.goto()` or a `page.on('response')` listener) or an `APIResponse` (from the
 * `request` fixture).
 *
 * Every page (HTML) needs an enforced Content-Security-Policy built on `default-src` of
 * `'self'` or `'none'`, with `frame-ancestors 'none'` and no `'unsafe-inline'` or
 * `'unsafe-eval'` for scripts or styles. Every page and every JSON answer needs
 * `X-Content-Type-Options: nosniff` and `Referrer-Policy: same-origin` (or `no-referrer`).
 * No answer may name the server's software and its version (`X-Powered-By`, a `Server`
 * with a version in it), and no page, JSON or text answer may show an error's detail (a
 * stack trace, a source file on the server with a line number, a database's error) or
 * an address in a private range (10/8, 172.16/12, 192.168/16).
 *
 * A redirect, and a 304 or 204 with no body, is held only to the rule on the server's
 * software.
 *
 * @param {import('./security.d.ts').CheckedResponse} response
 * @param {import('./security.d.ts').SecurityOptions} [options]
 * @returns {Promise<string[]>}
 */
export async function responseProblems(response, { skip = {} } = {}) {
  const passed = skipped(skip)
  const found = await check(response, await headersOf(response), passed)
  return found.map(({ rule, where, what }) => `${rule}: ${where} — ${what}`)
}

/**
 * responseProblems' checks, on headers already read, as lower-cased names to values: each
 * problem as its rule, the answer's path and what is wrong.
 */
async function check(response, headers, passed) {
  const url = new URL(response.url())
  const where = url.pathname
  const problems = []
  const add = (rule, what) => {
    if (!passed.has(rule)) {
      problems.push({ rule, where, what })
    }
  }
  const first = (name) => headers.get(name)?.[0]

  for (const name of SOFTWARE_HEADERS) {
    if (headers.has(name)) {
      add('version-header', `${name} names the server's software ("${first(name)}")`)
    }
  }
  const server = first('server')
  if (server !== undefined && /\d/.test(server)) {
    add('version-header', `server names its software's version ("${server}")`)
  }

  const status = response.status()
  if ((status >= 300 && status < 400) || status === 204) {
    return problems
  }
  const type = (first('content-type') ?? '').toLowerCase()
  const html = type.startsWith('text/html')
  const json = /^application\/(?:[\w.-]+\+)?json\b/.test(type)

  if (html) {
    const enforced = headers.get('content-security-policy') ?? []
    if (enforced.length === 0) {
      add(
        'csp',
        headers.has('content-security-policy-report-only')
          ? 'its Content-Security-Policy is only report-only'
          : 'no Content-Security-Policy header',
      )
    } else {
      const set = policies(enforced)
      const sets = (directive, allowed) =>
        set.some((policy) => {
          const sources = policy.get(directive)
          return sources?.length === 1 && allowed.includes(sources[0])
        })
      if (!sets('default-src', ["'self'", "'none'"])) {
        add('csp-default-src', "the policy's default-src isn't 'self' or 'none'")
      }
      if (!sets('frame-ancestors', ["'none'"])) {
        add('csp-frame-ancestors', "the policy doesn't set frame-ancestors 'none'")
      }
      for (const policy of set) {
        for (const [directive, sources] of policy) {
          if (!/^(?:default-src|script-src|style-src)/.test(directive)) {
            continue
          }
          for (const unsafe of ["'unsafe-inline'", "'unsafe-eval'"]) {
            if (sources.includes(unsafe)) {
              add('csp-unsafe', `the policy's ${directive} allows ${unsafe}`)
            }
          }
        }
      }
    }
  }

  if ((html || json) && status !== 304) {
    if ((first('x-content-type-options') ?? '').trim().toLowerCase() !== 'nosniff') {
      add('nosniff', 'no X-Content-Type-Options: nosniff')
    }
    const referrer = (headers.get('referrer-policy') ?? [])
      .flatMap((value) => value.split(','))
      .map((value) => value.trim().toLowerCase())
      .filter((value) => value !== '')
      .at(-1)
    if (referrer !== 'same-origin' && referrer !== 'no-referrer') {
      add(
        'referrer-policy',
        referrer === undefined
          ? 'no Referrer-Policy'
          : `Referrer-Policy is ${referrer}, not same-origin`,
      )
    }
  }

  const length = Number(first('content-length') ?? 0)
  if (
    (html || json || type.startsWith('text/plain')) &&
    status !== 304 &&
    !url.pathname.endsWith('.map') &&
    length <= LARGEST_BODY &&
    !(passed.has('error-detail') && passed.has('private-address'))
  ) {
    const body = await bodyOf(response)
    for (const pattern of ERROR_DETAIL) {
      const found = pattern.exec(body)
      if (found) {
        add('error-detail', `it shows an error's detail ("${found[0].slice(0, 80)}")`)
        break
      }
    }
    for (const [address, a, b, c, d] of body.matchAll(IPV4)) {
      if ([a, b, c, d].every((part) => Number(part) <= 255) && isPrivate(Number(a), Number(b))) {
        add('private-address', `it names ${address}, an address on a private network`)
        break
      }
    }
  }
  return problems
}

/**
 * What is wrong with the site's cookies, from `context.cookies(origin)`: each must be
 * HttpOnly, unless the page's own script reads it (`scriptCookies`, by name, with the
 * reason), and SameSite Lax or Strict. The suites run over plain HTTP, so Secure is left
 * to production.
 *
 * @param {import('./security.d.ts').CheckedCookie[]} cookies
 * @param {import('./security.d.ts').SecurityOptions} [options]
 * @returns {string[]}
 */
export function cookieProblems(cookies, { skip = {}, scriptCookies = {} } = {}) {
  const passed = skipped(skip)
  for (const [name, reason] of Object.entries(scriptCookies)) {
    if (typeof reason !== 'string' || reason.trim() === '') {
      throw new Error(`scriptCookies names '${name}' without a reason; give it one.`)
    }
  }
  const problems = []
  for (const cookie of cookies) {
    if (!cookie.httpOnly && !(cookie.name in scriptCookies) && !passed.has('cookie-httponly')) {
      problems.push(`cookie-httponly: cookie ${cookie.name} — a script on the page can read it`)
    }
    if (
      cookie.sameSite !== 'Lax' &&
      cookie.sameSite !== 'Strict' &&
      !passed.has('cookie-samesite')
    ) {
      problems.push(
        `cookie-samesite: cookie ${cookie.name} — SameSite is ${cookie.sameSite} (or unset), so another site's requests carry it`,
      )
    }
  }
  return problems
}

/**
 * Watches every answer from the site that the page receives, from now on, and returns
 * `problems()`, which waits for the checks under way and returns what responseProblems
 * found on all of them, then cookieProblems on the site's cookies. A problem found on
 * several answers is one line, naming the first answer's path and how many others had it
 * (`version-header: / and 41 other answers — ...`).
 *
 * Answers from other origins (a CDN, Cloudflare's Turnstile) are passed over, as is one
 * a service worker made. So is one with no `Date` header: every server sends one, and
 * Playwright's `route.fulfill()` doesn't, so it is an answer a spec made up rather than
 * the site's. One a spec changed with `route.fulfill({ response, ... })` keeps the
 * server's headers, and is checked.
 *
 * @param {import('./security.d.ts').WatchedPage} page
 * @param {import('./security.d.ts').SecurityOptions & { origin: string | undefined }} options
 * @returns {{ problems: () => Promise<string[]> }}
 */
export function watchSecurity(page, { origin, skip = {}, scriptCookies = {} } = {}) {
  if (!origin) {
    throw new Error("watchSecurity needs the site's origin, such as the baseURL fixture.")
  }
  const site = new URL(origin).origin
  const passed = skipped(skip)
  const checks = []
  page.on('response', (response) => {
    if (new URL(response.url()).origin !== site || response.fromServiceWorker?.()) {
      return
    }
    checks.push(
      (async () => {
        const headers = await headersOf(response)
        return headers.has('date') ? check(response, headers, passed) : []
      })().catch(() => []),
    )
  })
  return {
    async problems() {
      const found = []
      // A check may finish while another answer arrives, so wait until none is left.
      for (let done = 0; done < checks.length;) {
        const batch = checks.slice(done)
        done = checks.length
        found.push(...(await Promise.all(batch)).flat())
      }
      // Each problem once, with the paths it was found on, in the order first found.
      const paths = new Map()
      for (const { rule, where, what } of found) {
        const key = `${rule}\n${what}`
        paths.set(key, new Set([...(paths.get(key) ?? []), where]))
      }
      const lines = [...paths].map(([key, where]) => {
        const [rule, what] = key.split('\n')
        const [first] = where
        const others = where.size - 1
        const more =
          others === 0 ? '' : ` and ${String(others)} other answer${others === 1 ? '' : 's'}`
        return `${rule}: ${first}${more} — ${what}`
      })
      lines.push(...cookieProblems(await page.context().cookies(site), { skip, scriptCookies }))
      return lines
    },
  }
}
