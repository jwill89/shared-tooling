/**
 * An attack on a project's API, from its OpenAPI document: Schemathesis sends each
 * operation what the document allows, what it doesn't and what sits on the edge, thousands
 * of requests as each kind of user, and this reports what the server got wrong. First goes
 * the list it makes for each operation, the whole of it, which breaks each of the
 * document's rules in turn; then requests at random, for as long as `seconds` says.
 *
 *   // e2e/api.attack.ts, under a playwright.api.config.ts of its own
 *   import { attackApi } from '../../shared/test/e2e/api.js'
 *   test('the API stands up to made-up requests', async () => {
 *     expect(
 *       await attackApi({
 *         spec: 'src/api/openapi.json',
 *         url: `${origin}/api/v1`,
 *         users: { visitor: {}, member: { Cookie: 'session=...' } },
 *         endsSession: ['POST /auth/logout'],
 *       }),
 *     ).toEqual([])
 *   })
 *
 * It writes, deletes and fills the disk, so it only takes a server on this machine: one the
 * end-to-end suite starts, on a database made for the run.
 *
 * Each problem is one line, `<rule>: <METHOD /path> as <user> — <what is wrong>`, and `log`
 * is given Schemathesis's account of it, with a curl to repeat it. A problem that is right
 * as it is goes in `allow`, with the reason at the call.
 *
 * Schemathesis runs through uv (`uvx`), which fetches it, at the release pinned here, the
 * first time.
 */
import { spawn } from 'node:child_process'
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import path from 'node:path'
import { fileURLToPath } from 'node:url'
import { responseProblems } from './security.js'

const SCHEMATHESIS = '4.36.5'

/**
 * Schemathesis's checks that find a hole or an answer nobody meant to give, by the name a
 * problem line starts with. The others hold the document to details: which statuses it
 * lists, and that every value it allows is taken, which a rule across two fields breaks.
 */
const CHECKS = [
  // A 5xx: input the server fell over on. A 502, 503 or 504 isn't one (WITHOUT_ITS_SOURCES).
  'not_a_server_error',
  // An operation the document says needs signing in, answered without, or with made-up
  // credentials.
  'ignored_auth',
  // What was deleted still being there.
  'use_after_free',
  // An answer with a field the document doesn't list, or of another kind than it says.
  'response_schema_conformance',
  'content_type_conformance',
  // Input the document rules out, taken.
  'negative_data_rejection',
]

/** One user's object, read as another. It needs two users who are each other's `peers`. */
const PEERS_CHECK = 'object_level_authorization'

/**
 * Rules of its own: a run that hardly reached the API, and those of security.js that hold for
 * an API's answers, whose errors are where a server says too much.
 */
const OWN_RULES = [
  'not-tried',
  'signed-out',
  'turned-away',
  'version-header',
  'error-detail',
  'private-address',
  'nosniff',
]

/** What attackApi's `allow` can name. */
export const API_RULES = [...CHECKS, PEERS_CHECK, ...OWN_RULES]

/** What api_hooks.py ends a run with that took longer than it may, as `timeout` does. */
const TOO_SLOW = 124

/** The share of an operation's requests a rate limit may turn away before it counts as untried. */
const MOST_TURNED_AWAY = 0.5

/** What Schemathesis calls the operations it runs one after another, each on the last's answer. */
const SEQUENCES = 'Stateful tests'

const METHODS = ['get', 'put', 'post', 'delete', 'options', 'head', 'patch', 'trace']

/**
 * The methods tried on a path whose document hasn't got them: Schemathesis's own but QUERY,
 * which PHP's built-in server refuses with a 501 before any of the app's code runs.
 */
const TRIED_METHODS = METHODS.filter((method) => method !== 'head')

/**
 * What an app says of an outside service it can't reach or isn't set up for. Nothing stands
 * in front of the server here, so only its own code sends one.
 */
const WITHOUT_ITS_SOURCES = [502, 503, 504]

const LOCAL = new Set(['localhost', '127.0.0.1', '[::1]'])

/** The document's operations, each with its name (`GET /notes`). */
function operationsOf(document) {
  return Object.entries(document.paths ?? {}).flatMap(([route, item]) =>
    METHODS.filter((method) => method in item).map((method) => ({
      name: `${method.toUpperCase()} ${route}`,
      operation: item[method],
    })),
  )
}

function reasons(option, given) {
  for (const [name, reason] of Object.entries(given)) {
    if (typeof reason !== 'string' || reason.trim() === '') {
      throw new Error(`${option} names '${name}' without a reason; give it one.`)
    }
  }
}

/**
 * The document with each answer's schemas closed: an object may hold only the fields it
 * lists, so one the server adds and nobody wrote down is a problem. The document itself
 * leaves them open where its generator does, and requests are left as they are.
 */
export function closeAnswers(document) {
  const doc = structuredClone(document)
  const schemas = doc.components?.schemas ?? {}
  const made = new Map()

  // `open` is a part of a larger object, whose other fields only the whole knows of.
  const named = (ref, open) => {
    const name = ref.replace('#/components/schemas/', '')
    if (name === ref || !Object.hasOwn(schemas, name)) {
      return ref
    }
    const copy = `${name}.${open ? 'part' : 'answer'}`
    if (!made.has(copy)) {
      made.set(copy, null)
      made.set(copy, close(schemas[name], open))
    }
    return `#/components/schemas/${copy}`
  }
  const close = (schema, open = false) => {
    if (schema === null || typeof schema !== 'object') {
      return schema
    }
    const out = { ...schema }
    const joined = ['$ref', 'allOf', 'anyOf', 'oneOf'].filter((key) => key in schema)
    // An object made of parts: its own fields beside others', or all of several schemas.
    const whole = 'allOf' in schema || (joined.length > 0 && 'properties' in schema)
    if ('$ref' in schema) {
      out.$ref = named(schema.$ref, open || whole)
    }
    for (const key of ['allOf', 'anyOf', 'oneOf']) {
      if (key in schema) {
        out[key] = schema[key].map((part) => close(part, open || whole))
      }
    }
    if ('properties' in schema) {
      out.properties = Object.fromEntries(
        Object.entries(schema.properties).map(([name, value]) => [name, close(value)]),
      )
    }
    for (const key of ['items', 'additionalProperties']) {
      if (key in schema) {
        out[key] = close(schema[key])
      }
    }
    if (!open && !('additionalProperties' in schema) && !('unevaluatedProperties' in schema)) {
      if (whole) {
        out.unevaluatedProperties = false
      } else if ('properties' in schema) {
        out.additionalProperties = false
      }
    }
    return out
  }

  const responses = [
    ...Object.values(doc.components?.responses ?? {}),
    ...operationsOf(doc).flatMap(({ operation }) => Object.values(operation.responses ?? {})),
  ]
  for (const response of responses) {
    for (const media of Object.values(response.content ?? {})) {
      if (media.schema) {
        media.schema = close(media.schema)
      }
    }
  }
  for (const [name, schema] of made) {
    schemas[name] = schema
  }
  return doc
}

/**
 * The document with each request as a server takes it. A body's read-only fields are left
 * out, since a server may pass over one that is sent, whatever is in it. With
 * emptyIsLeftOut, a body's optional field may be null and an optional value in the address
 * may be nothing, for a server that reads either as left out. The answers' schemas have to
 * be closed first, which gives them copies of their own.
 * @param {object} document
 * @param {boolean} emptyIsLeftOut
 * @returns {object}
 */
export function openRequests(document, emptyIsLeftOut) {
  // Through JSON, since a structured clone keeps what an answer's schema shares with its
  // request's, and a change to one would then change both.
  const doc = JSON.parse(JSON.stringify(document))
  const seen = new Set()
  const visit = (schema) => {
    if (schema === null || typeof schema !== 'object' || seen.has(schema)) {
      return
    }
    seen.add(schema)
    const name = schema.$ref?.replace('#/components/schemas/', '')
    visit(doc.components?.schemas?.[name] ?? null)
    for (const key of ['allOf', 'anyOf', 'oneOf']) {
      schema[key]?.forEach(visit)
    }
    visit(schema.items ?? null)
    visit(schema.additionalProperties ?? null)
    for (const [field, value] of Object.entries(schema.properties ?? {})) {
      if (value.readOnly) {
        delete schema.properties[field]
        schema.required = schema.required?.filter((one) => one !== field)
        continue
      }
      visit(value)
      if (emptyIsLeftOut && !schema.required?.includes(field)) {
        schema.properties[field] = { anyOf: [value, { type: 'null' }] }
      }
    }
  }
  for (const { operation } of operationsOf(doc)) {
    for (const parameter of operation.parameters ?? []) {
      if (emptyIsLeftOut && parameter.in === 'query' && !parameter.required && parameter.schema) {
        const { type } = parameter.schema
        parameter.schema = {
          // The types beside the choice too, since Schemathesis reads only those to tell a
          // list. One it can't tell goes out as a value per item, whatever `explode` says.
          ...(type && { type: [...new Set([type, 'string'].flat())] }),
          anyOf: [parameter.schema, { type: 'string', maxLength: 0 }],
        }
      }
    }
    for (const [kind, { schema }] of Object.entries(operation.requestBody?.content ?? {})) {
      if (kind.includes('json')) {
        visit(schema ?? null)
      }
    }
  }
  return doc
}

/** The check each kind of failure in Schemathesis's report came from, by the kind's code. */
const CHECK_OF = {
  ST101: 'not_a_server_error',
  ST102: 'not_a_server_error',
  ST104: 'content_type_conformance',
  ST105: 'content_type_conformance',
  ST106: 'content_type_conformance',
  ST108: 'response_schema_conformance',
  ST109: 'response_schema_conformance',
  ST110: 'response_schema_conformance',
  ST111: 'response_schema_conformance',
  ST121: 'not_a_server_error',
  ST201: 'negative_data_rejection',
  ST301: 'use_after_free',
  ST401: 'ignored_auth',
  ST402: PEERS_CHECK,
}

/** Runs Schemathesis as one user, and returns what it found and every answer it got. */
async function attackAs(name, settings) {
  const { work, users, headers, peers, knownValues, url, seconds, workers, seed } = settings
  const { operations, endsSession, leaveOut, listSeconds, log } = settings
  const file = (ending) => path.join(work, `${name}.${ending}`)
  const signedIn = Object.entries(users).filter(([, headers]) => Object.keys(headers).length > 0)
  const isPeer = peers.includes(name)
  const config = ['[phases.coverage]', `unexpected-methods = ${JSON.stringify(TRIED_METHODS)}`]
  const taken = JSON.stringify(['2xx', '3xx', '4xx', ...WITHOUT_ITS_SOURCES])
  config.push('[checks.not_a_server_error]', `expected-statuses = ${taken}`)
  if (Object.keys(headers).length > 0) {
    const entry = ([name, value]) => `${JSON.stringify(name)} = ${JSON.stringify(value)}`
    config.push('[headers]', ...Object.entries(headers).map(entry))
  }
  // Most requests, not all: how the API takes a value it doesn't know is tried too.
  const known = Object.entries(knownValues)
  for (const [index, [, values]] of known.entries()) {
    config.push(`[dictionaries.known${String(index)}]`, `values = ${JSON.stringify(values)}`)
  }
  if (known.length > 0) {
    config.push('[parameters]')
    for (const [index, [parameter]] of known.entries()) {
      config.push(
        `${JSON.stringify(parameter)} = { dictionary = "known${String(index)}", probability = 0.9 }`,
      )
    }
  }
  if (Object.keys(users[name]).length > 0) {
    const auth = signedIn.map(([user, headers]) => ({
      name: user,
      fixedHeaders: Object.entries(headers).map(([header, value]) => ({ name: header, value })),
    }))
    await writeFile(file('auth.json'), JSON.stringify({ schemaVersion: '0.2.0', auth }))
    config.push('[auth.wfc]', `path = ${JSON.stringify(file('auth.json'))}`)
    config.push(`user = ${JSON.stringify(name)}`)
    if (isPeer) {
      config.push(`peers = ${JSON.stringify(peers)}`)
    }
  }
  const out = new Set([
    ...Object.keys(leaveOut),
    ...(Object.keys(users[name]).length > 0 ? endsSession : []),
  ])
  for (const operation of out) {
    config.push('[[operations]]', `include-name = ${JSON.stringify(operation)}`, 'enabled = false')
  }
  await writeFile(file('toml'), config.join('\n'))
  await writeFile(file('answers.jsonl'), '')

  const checks = isPeer ? [...CHECKS, PEERS_CHECK] : CHECKS
  /** A run of some of Schemathesis's phases; its report is null if it took over `longest` seconds. */
  const run = async (phases, limits, longest) => {
    const reportFile = file(`${phases[0]}.json`)
    const args = ['--from', `schemathesis==${SCHEMATHESIS}`, 'schemathesis']
    args.push('--config-file', file('toml'), 'run', path.join(work, 'openapi.json'))
    args.push('--url', url, '--checks', checks.join(','), '--seed', String(seed))
    args.push('--phases', phases.join(','), '--workers', String(workers), ...limits)
    args.push('--continue-on-failure', '--generation-database', 'none', '--request-timeout', '20')
    // One cut connection among thousands says nothing about the server. One that is cut each
    // time does, and ends the run.
    args.push('--request-retries', '2')
    args.push('--report', 'json', '--report-json-path', reportFile)
    const written = []
    const code = await new Promise((resolve, reject) => {
      const child = spawn('uvx', args, {
        cwd: work,
        env: {
          ...process.env,
          PYTHONUTF8: '1',
          SCHEMATHESIS_HOOKS: 'api_hooks',
          PYTHONPATH: path.dirname(fileURLToPath(import.meta.url)),
          PYTHONDONTWRITEBYTECODE: '1',
          ATTACK_ANSWERS: file('answers.jsonl'),
          ATTACK_CREDENTIALS: JSON.stringify(users[name]),
          ATTACK_LONGEST: String(longest ?? ''),
        },
      })
      child.stdout.on('data', (data) => written.push(data))
      child.stderr.on('data', (data) => written.push(data))
      child.on('error', (error) => {
        reject(
          error.code === 'ENOENT'
            ? new Error('uvx is missing: install uv (https://docs.astral.sh/uv/) and run again.')
            : error,
        )
      })
      child.on('exit', resolve)
    })
    const said = Buffer.concat(written).toString('utf8')
    if (code === TOO_SLOW) {
      return { said, report: null }
    }
    const report = await readFile(reportFile, 'utf8').then(JSON.parse, () => null)
    // 0 is a clean run and 1 one that found something; anything else never got to run.
    if (report === null || (code !== 0 && code !== 1) || report.errors.length > 0) {
      throw new Error(
        `Schemathesis couldn't finish as ${name} (exit code ${String(code)}):\n${said}`,
      )
    }
    return { said, report }
  }
  // In one run with a limit on its time, Schemathesis gives each operation an even share of a
  // third of it for the list, and drops what is left of the list when that is spent.
  const list = await run(['examples', 'coverage'], [], listSeconds)
  const runs = [list]
  if (list.report !== null) {
    runs.push(await run(['fuzzing', 'stateful'], ['--max-time', String(seconds)]))
    const [made, random] = runs.map(({ report }) => String(report.test_cases.generated))
    log(`as ${name}: ${made} requests made for the operations, then ${random} at random`)
  }
  const answers = (await readFile(file('answers.jsonl'), 'utf8'))
    .split('\n')
    .filter((line) => line !== '')
    .map((line) => JSON.parse(line))
  const toTry = [...operations].filter((operation) => !out.has(operation))
  return {
    name,
    failures: runs.flatMap(({ report }) => report?.failures ?? []),
    said: runs.map(({ said }) => said),
    answers,
    toTry,
    tooSlow: list.report === null,
  }
}

/** An answer as security.js reads one. */
function asResponse({ operation, status, headers, body }) {
  return {
    url: () => `http://localhost${operation.slice(operation.indexOf(' ') + 1)}`,
    status: () => status,
    headersArray: () =>
      Object.entries(headers).flatMap(([name, values]) => values.map((value) => ({ name, value }))),
    text: () => body,
  }
}

/** The operations the document says need signing in. */
function guarded(document) {
  const needs = (security) =>
    (security?.length ?? 0) > 0 && security.every((one) => Object.keys(one).length > 0)
  return new Set(
    operationsOf(document)
      .filter(({ operation }) => needs(operation.security ?? document.security))
      .map(({ name }) => name),
  )
}

/** Whether a user isn't signed in, or no longer: at the run's end, it is only told to sign in. */
function signedOut(answers, guardedOnes) {
  const sent = answers.filter((a) => a.itsOwn && a.signedIn && guardedOnes.has(a.operation))
  const end = sent.slice(-Math.ceil(sent.length / 4))
  return (
    !end.some(({ status }) => status < 300) &&
    end.filter(({ status }) => status === 401).length > end.length / 2
  )
}

/** What one user's run found, each as its rule, operation, user and what is wrong. */
async function found({ name, failures, answers, toTry, tooSlow }, guardedOnes) {
  const problems = []
  const add = (rule, operation, what) => problems.push({ rule, operation, name, what })
  for (const { type, code, title, operations } of failures) {
    for (const operation of operations) {
      add(CHECK_OF[code] ?? type, operation, title)
    }
  }
  if (signedOut(answers, guardedOnes)) {
    add(
      'signed-out',
      '*',
      'it is only told to sign in (401) by the end, so its session is no good or an operation ended it; name that one in endsSession',
    )
  }
  const byOperation = Map.groupBy(answers, (answer) => answer.operation)
  if (tooSlow) {
    add(
      'not-tried',
      '*',
      'the list of requests made for the operations took too long to send; find what is slow, or give it more listSeconds',
    )
  }
  // What nothing was sent to has nothing found in it.
  for (const operation of tooSlow ? [] : toTry) {
    if (!byOperation.get(operation)?.some(({ itsOwn }) => itsOwn)) {
      add('not-tried', operation, 'not a single request to it was sent')
    }
  }
  for (const [operation, got] of byOperation) {
    const tried = got.filter(({ itsOwn }) => itsOwn)
    const away = tried.filter(({ status }) => status === 429).length
    if (away > tried.length * MOST_TURNED_AWAY) {
      add(
        'turned-away',
        operation,
        'most of its requests were turned away as too many (429), so it was hardly tried',
      )
    }
    const seen = new Set()
    for (const answer of got) {
      for (const line of await responseProblems(asResponse(answer))) {
        const [, rule, what] = /^([\w-]+): .*? — (.*)$/s.exec(line)
        if (OWN_RULES.includes(rule) && !seen.has(rule)) {
          seen.add(rule)
          add(rule, operation, what)
        }
      }
    }
  }
  return problems
}

/** The problems as lines, one found on several operations or as several users once. */
function lines(problems) {
  const groups = Map.groupBy(problems, ({ rule, what }) => `${rule}\n${what}`)
  return [...groups.values()].map((group) => {
    const [{ rule, what }] = group
    const [first, ...others] = new Set(group.map(({ operation }) => operation))
    const more =
      others.length === 0 ? '' : ` and ${String(others.length)} more (${others.join(', ')})`
    const as = [...new Set(group.map(({ name }) => name))].join(' and ')
    return `${rule}: ${first}${more} as ${as} — ${what}`
  })
}

/**
 * Attacks the API and returns its problems, none when it stood up to it.
 *
 * @param {import('./api.d.ts').AttackOptions} options
 * @returns {Promise<string[]>}
 */
export async function attackApi({
  spec,
  url,
  users = { visitor: {} },
  headers = {},
  peers = [],
  knownValues = {},
  emptyIsLeftOut = false,
  cookies = {},
  endsSession = [],
  leaveOut = {},
  allow = [],
  seconds = 30,
  listSeconds = 180,
  workers = 4,
  seed = 1,
  log = console.log,
}) {
  if (!LOCAL.has(new URL(url).hostname)) {
    throw new Error(`attackApi only attacks a server on this machine, not ${url}.`)
  }
  reasons('leaveOut', leaveOut)
  for (const { rule, operation, reason } of allow) {
    if (!API_RULES.includes(rule)) {
      throw new Error(`allow names '${rule}', which isn't one of: ${API_RULES.join(', ')}.`)
    }
    reasons('allow', { [`${rule}: ${operation}`]: reason })
  }
  const document = JSON.parse(await readFile(spec, 'utf8'))
  const operations = new Set(operationsOf(document).map(({ name }) => name))
  const named = [...endsSession, ...Object.keys(leaveOut), ...allow.map((a) => a.operation)]
  for (const operation of named) {
    if (operation !== '*' && operation !== SEQUENCES && !operations.has(operation)) {
      throw new Error(`The API has no operation '${operation}', which attackApi is told of.`)
    }
  }
  for (const scheme of Object.values(document.components?.securitySchemes ?? {})) {
    if (scheme.in === 'cookie' && cookies[scheme.name]) {
      scheme.name = cookies[scheme.name]
    }
  }

  const work = await mkdtemp(path.join(tmpdir(), 'attack-api-'))
  try {
    const closed = closeAnswers(document)
    const given = openRequests(closed, emptyIsLeftOut)
    await writeFile(path.join(work, 'openapi.json'), JSON.stringify(given))
    const settings = {
      ...{ work, users, headers, peers, knownValues, url, seconds, workers, seed },
      ...{ operations, endsSession, leaveOut, listSeconds, log },
    }
    // Every user's run ends before what one of them threw is passed on: they share the folder
    // that is then deleted, and one still running would fail that, in place of the reason.
    const ended = await Promise.allSettled(
      Object.keys(users).map((name) => attackAs(name, settings)),
    )
    const failed = ended.find(({ status }) => status === 'rejected')
    if (failed) {
      throw failed.reason
    }
    const runs = ended.map(({ value }) => value)

    // What no user got through to, which the run says nothing about.
    const answered = new Set()
    for (const { operation, itsOwn, status } of runs.flatMap((run) => run.answers)) {
      if (itsOwn && status < 300) {
        answered.add(operation)
      }
    }
    const untried = [...operations].filter((o) => !answered.has(o) && !Object.hasOwn(leaveOut, o))
    log(
      `${String(answered.size)} of ${String(operations.size)} operations were made to work.` +
        (untried.length > 0 ? ` These only ever refused: ${untried.join(', ')}.` : ''),
    )

    const problems = []
    for (const run of runs) {
      const left = (await found(run, guarded(document))).filter(
        ({ rule, operation }) =>
          !allow.some((a) => a.rule === rule && (a.operation === operation || a.operation === '*')),
      )
      problems.push(...left)
      if (left.length > 0) {
        // Schemathesis's own account: what was sent, what came back, and a curl to repeat it.
        for (const said of run.said) {
          log(/^=+ FAILURES =+$.*?(?=^=+ [A-Z]+ =+$)/ms.exec(said)?.[0] ?? '')
        }
      }
    }
    return lines(problems)
  } finally {
    await rm(work, { recursive: true, force: true, maxRetries: 5 })
  }
}
