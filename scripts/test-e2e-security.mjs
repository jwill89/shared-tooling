/**
 * Tests test/e2e/security.js on made-up answers: what `task test` and CI's web job run.
 * Each case builds an answer as Playwright hands one over (its URL, status, headers and
 * body), or a page that hands the watcher several, and checks the problem lines exactly.
 * It prints ok or FAIL for each case, and exits 1 when any fails.
 */
import { deepStrictEqual, rejects, throws } from 'node:assert/strict'
import { cookieProblems, responseProblems, watchSecurity } from '../test/e2e/security.js'

const site = 'http://127.0.0.1:8140'

/** The headers a page that meets every rule is sent with. */
const good = {
  Date: 'Sun, 20 Dec 2026 12:00:00 GMT',
  'Content-Type': 'text/html; charset=utf-8',
  'Content-Security-Policy':
    "default-src 'self'; script-src 'self' 'nonce-abc' 'wasm-unsafe-eval'; style-src 'self' 'nonce-abc'; frame-ancestors 'none'",
  'X-Content-Type-Options': 'nosniff',
  'Referrer-Policy': 'same-origin',
}

/**
 * An answer as Playwright's Response hands it over: `headers` are changed from the good
 * page's (a null drops one), or given as a list of [name, value] pairs with `list`.
 */
function answer({
  path = '/',
  status = 200,
  headers = {},
  list,
  body = '',
  async = true,
  text,
} = {}) {
  const pairs =
    list ?? Object.entries({ ...good, ...headers }).filter(([, value]) => value !== null)
  const array = pairs.map(([name, value]) => ({ name, value }))
  return {
    url: () => `${site}${path}?token=secret`,
    status: () => status,
    headersArray: () => (async ? Promise.resolve(array) : array),
    text: text ?? (() => Promise.resolve(body)),
  }
}

/** A JSON answer with the good page's headers, changed as given. */
const api = (headers = {}, body = '{}') =>
  answer({
    path: '/api/items',
    headers: { 'Content-Type': 'application/json', 'Content-Security-Policy': null, ...headers },
    body,
  })

/** A page for the watcher: `emit` hands it an answer, as a navigation would. */
function page(cookies = []) {
  const listeners = []
  return {
    on: (event, listener) => {
      if (event === 'response') {
        listeners.push(listener)
      }
    },
    emit: (response) => listeners.forEach((listener) => listener(response)),
    context: () => ({ cookies: async (url) => (url === site ? cookies : []) }),
  }
}

const cookie = (name, httpOnly, sameSite) => ({ name, httpOnly, sameSite })

const cases = [
  [
    'a page that meets every rule, wasm-unsafe-eval among its sources',
    async () => deepStrictEqual(await responseProblems(answer()), []),
  ],
  [
    'an APIResponse, whose headers come at once',
    async () => deepStrictEqual(await responseProblems(answer({ async: false })), []),
  ],
  [
    'a page with no policy',
    async () =>
      deepStrictEqual(
        await responseProblems(answer({ headers: { 'Content-Security-Policy': null } })),
        ['csp: / — no Content-Security-Policy header'],
      ),
  ],
  [
    'a page whose policy is report-only, never naming the query',
    async () =>
      deepStrictEqual(
        await responseProblems(
          answer({
            path: '/tags',
            headers: {
              'Content-Security-Policy': null,
              'Content-Security-Policy-Report-Only': good['Content-Security-Policy'],
            },
          }),
        ),
        ['csp: /tags — its Content-Security-Policy is only report-only'],
      ),
  ],
  [
    'a policy loosened in each way it can be',
    async () =>
      deepStrictEqual(
        await responseProblems(
          answer({
            headers: {
              'Content-Security-Policy':
                "default-src 'self' data:; script-src 'self' 'unsafe-eval'; style-src-attr 'unsafe-inline'",
            },
          }),
        ),
        [
          "csp-default-src: / — the policy's default-src isn't 'self' or 'none'",
          "csp-frame-ancestors: / — the policy doesn't set frame-ancestors 'none'",
          "csp-unsafe: / — the policy's script-src allows 'unsafe-eval'",
          "csp-unsafe: / — the policy's style-src-attr allows 'unsafe-inline'",
        ],
      ),
  ],
  [
    "default-src 'none', and the policy's parts in two headers",
    async () =>
      deepStrictEqual(
        await responseProblems(
          answer({
            list: [
              ['Date', good.Date],
              ['Content-Type', 'text/html'],
              ['Content-Security-Policy', "default-src 'none'"],
              ['Content-Security-Policy', "frame-ancestors 'none'"],
              ['X-Content-Type-Options', 'nosniff'],
              ['Referrer-Policy', 'no-referrer'],
            ],
          }),
        ),
        [],
      ),
  ],
  [
    'a JSON answer without nosniff or a referrer policy',
    async () =>
      deepStrictEqual(
        await responseProblems(api({ 'X-Content-Type-Options': null, 'Referrer-Policy': null })),
        [
          'nosniff: /api/items — no X-Content-Type-Options: nosniff',
          'referrer-policy: /api/items — no Referrer-Policy',
        ],
      ),
  ],
  [
    'a referrer policy that sends the origin elsewhere, and a list whose last is same-origin',
    async () => {
      deepStrictEqual(
        await responseProblems(api({ 'Referrer-Policy': 'strict-origin-when-cross-origin' })),
        [
          'referrer-policy: /api/items — Referrer-Policy is strict-origin-when-cross-origin, not same-origin',
        ],
      )
      deepStrictEqual(
        await responseProblems(api({ 'Referrer-Policy': 'no-referrer, same-origin' })),
        [],
      )
    },
  ],
  [
    'problem details as JSON are held to the same headers',
    async () =>
      deepStrictEqual(
        await responseProblems(
          api({ 'Content-Type': 'application/problem+json', 'X-Content-Type-Options': null }),
        ),
        ['nosniff: /api/items — no X-Content-Type-Options: nosniff'],
      ),
  ],
  [
    "an image or a script, which needs none of a page's headers",
    async () =>
      deepStrictEqual(
        await responseProblems(
          answer({
            path: '/app.js',
            list: [
              ['Date', good.Date],
              ['Content-Type', 'text/javascript'],
            ],
            body: 'at /home/runner/app.js:12',
          }),
        ),
        [],
      ),
  ],
  [
    "headers that name the server's software, a Server without a version passing",
    async () => {
      deepStrictEqual(
        await responseProblems(
          api({ 'X-Powered-By': 'PHP/8.5.14', Server: 'Apache/2.4.58 (Ubuntu)' }),
        ),
        [
          'version-header: /api/items — x-powered-by names the server\'s software ("PHP/8.5.14")',
          'version-header: /api/items — server names its software\'s version ("Apache/2.4.58 (Ubuntu)")',
        ],
      )
      deepStrictEqual(await responseProblems(api({ Server: 'cloudflare' })), [])
    },
  ],
  [
    'a redirect, held only to the software rule',
    async () =>
      deepStrictEqual(
        await responseProblems(
          answer({
            status: 302,
            list: [
              ['Date', good.Date],
              ['Location', '/x/'],
              ['X-Powered-By', 'Express'],
            ],
          }),
        ),
        ['version-header: / — x-powered-by names the server\'s software ("Express")'],
      ),
  ],
  [
    "an error's detail, each kind",
    async () => {
      const bodies = [
        ['<b>Fatal error</b>:  Uncaught Error', '<b>Fatal error</b>:'],
        [
          'PHP Warning: Undefined variable $x in /var/www/app/x.php on line 4',
          'Warning: Undefined variable $x in /var/www/app/x.php on line 4',
        ],
        ['panic: oops\n\ngoroutine 1 [running]:\nmain.main()', 'goroutine 1 [running]:'],
        ['Traceback (most recent call last):\n  File "x"', 'Traceback (most recent call last):'],
        ['{"error":"at /home/runner/work/app/server.go:88"}', '/home/runner/work/app/server.go:88'],
        [
          '{"message":"x","file":"/var/www/app/Http/Kernel.php","line":12}',
          '"file":"/var/www/app/Http/Kernel.php","line":12',
        ],
        ['{"error":"SQLSTATE[HY000]: General error"}', 'SQLSTATE[HY000]'],
        ['{"error":"no such table: users"}', 'no such table: users'],
      ]
      for (const [body, shown] of bodies) {
        deepStrictEqual(
          await responseProblems(api({}, body)),
          [`error-detail: /api/items — it shows an error's detail ("${shown}")`],
          body,
        )
      }
    },
  ],
  [
    'a page that only mentions an error, or shows a path with no line',
    async () =>
      deepStrictEqual(
        await responseProblems(
          answer({
            body: '<p>A warning: Fatal errors are rare. Files live in /var/www/example.</p>',
          }),
        ),
        [],
      ),
  ],
  [
    "an address on a private network, and look-alikes that aren't",
    async () => {
      deepStrictEqual(await responseProblems(api({}, '{"host":"192.168.0.102"}')), [
        'private-address: /api/items — it names 192.168.0.102, an address on a private network',
      ])
      deepStrictEqual(await responseProblems(api({}, '{"a":"172.20.1.9"}')), [
        'private-address: /api/items — it names 172.20.1.9, an address on a private network',
      ])
      deepStrictEqual(
        await responseProblems(
          api(
            {},
            '{"a":"110.0.0.1","b":"v1.10.0.0.1","c":"10.0.0.256","d":"172.32.0.1","e":"127.0.0.1","f":"10.1.2.3.4"}',
          ),
        ),
        [],
      )
    },
  ],
  [
    'a body the browser no longer has, and a source map',
    async () => {
      deepStrictEqual(
        await responseProblems(
          answer({ text: () => Promise.reject(new Error('Response body is unavailable')) }),
        ),
        [],
      )
      // A source map holds the app's own code, which may name any path; only its headers count.
      deepStrictEqual(
        await responseProblems(
          answer({
            path: '/assets/app.js.map',
            headers: { 'Content-Type': 'application/json', 'Content-Security-Policy': null },
            body: '{"x":"at /src/app.ts:1"}',
          }),
        ),
        [],
      )
    },
  ],
  [
    'skip passes over a rule, with its reason',
    async () => {
      deepStrictEqual(
        await responseProblems(api({}, '{"host":"192.168.0.1"}'), {
          skip: { 'private-address': 'the setup page shows the device it set up' },
        }),
        [],
      )
      await rejects(
        responseProblems(api(), { skip: { 'private-adress': 'typo' } }),
        /skip names 'private-adress', which isn't one of the rules/,
      )
      await rejects(
        responseProblems(api(), { skip: { csp: ' ' } }),
        /skip passes over 'csp' without a reason/,
      )
    },
  ],
  [
    'cookies a script can read, or another site can send',
    async () => {
      deepStrictEqual(
        cookieProblems(
          [
            cookie('session', true, 'Lax'),
            cookie('pref', false, 'Strict'),
            cookie('track', true, 'None'),
            cookie('theme', false, 'Lax'),
          ],
          { scriptCookies: { theme: 'read before the page draws' } },
        ),
        [
          'cookie-httponly: cookie pref — a script on the page can read it',
          "cookie-samesite: cookie track — SameSite is None (or unset), so another site's requests carry it",
        ],
      )
      throws(
        () => cookieProblems([], { scriptCookies: { theme: '' } }),
        /scriptCookies names 'theme' without a reason/,
      )
    },
  ],
  [
    'the watcher: each problem once with how many answers had it, the cookies, nothing a spec or another site made',
    async () => {
      const watched = page([cookie('session', false, 'Lax')])
      const watch = watchSecurity(watched, { origin: `${site}/somewhere` })
      const bare = answer({ headers: { 'Content-Security-Policy': null } })
      watched.emit(bare)
      watched.emit(answer({ headers: { 'Content-Security-Policy': null } }))
      watched.emit(answer({ path: '/tags', headers: { 'Content-Security-Policy': null } }))
      watched.emit(answer({ path: '/about', headers: { 'Content-Security-Policy': null } }))
      watched.emit(answer({ headers: { Date: null, 'X-Content-Type-Options': null } }))
      watched.emit({
        ...answer({ headers: { 'X-Content-Type-Options': null } }),
        url: () => 'https://challenges.cloudflare.com/turnstile',
      })
      watched.emit({
        ...answer({ headers: { 'X-Content-Type-Options': null } }),
        fromServiceWorker: () => true,
      })
      deepStrictEqual(await watch.problems(), [
        'csp: / and 2 other answers — no Content-Security-Policy header',
        'cookie-httponly: cookie session — a script on the page can read it',
      ])
      throws(
        () => watchSecurity(page(), { origin: undefined }),
        /watchSecurity needs the site's origin/,
      )
    },
  ],
  [
    'the watcher waits for an answer that arrives while it reads another',
    async () => {
      const watched = page()
      const watch = watchSecurity(watched, { origin: site })
      watched.emit(
        answer({
          text: async () => {
            watched.emit(api({ 'X-Content-Type-Options': null }))
            return ''
          },
        }),
      )
      deepStrictEqual(await watch.problems(), [
        'nosniff: /api/items — no X-Content-Type-Options: nosniff',
      ])
    },
  ],
]

let failed = 0
for (const [name, run] of cases) {
  try {
    await run()
    console.log(`ok    ${name}`)
  } catch (error) {
    failed++
    console.error(`FAIL  ${name}: ${error instanceof Error ? error.message : String(error)}`)
  }
}
process.exit(failed ? 1 : 0)
