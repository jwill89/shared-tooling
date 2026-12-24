/**
 * Tests test/e2e/api.js on small servers: what `task test` and CI's web job run. One does
 * as its OpenAPI document says and must come through with no problem; the other has a hole
 * of each kind, and the attack must find every one. It prints ok or FAIL for each case, and
 * exits 1 when any fails. It needs uv, which runs Schemathesis.
 */
import { deepStrictEqual, ok, rejects } from 'node:assert/strict'
import { mkdtemp, rm, writeFile } from 'node:fs/promises'
import { createServer } from 'node:http'
import { availableParallelism, tmpdir } from 'node:os'
import path from 'node:path'
import { setTimeout as sleep } from 'node:timers/promises'
import { attackApi, closeAnswers, openRequests } from '../test/e2e/api.js'

const json = (schema) => ({ content: { 'application/json': { schema } } })
const ref = (name) => ({ $ref: `#/components/schemas/${name}` })
const answers = (status, schema) => ({
  [status]: { description: 'Done', ...(schema ? json(schema) : {}) },
  default: { description: 'Refused', ...json(ref('Problem')) },
})
const id = [{ name: 'id', in: 'path', required: true, schema: { type: 'integer', minimum: 1 } }]
const signedIn = [{ session: [] }]

const DOCUMENT = {
  openapi: '3.1.0',
  info: { title: 'Notes', version: '1' },
  paths: {
    '/count': {
      get: {
        parameters: [
          { name: 'from', in: 'query', schema: { type: 'integer' } },
          {
            name: 'hours',
            in: 'query',
            explode: false,
            schema: { type: ['array', 'null'], items: { type: 'integer' }, maxItems: 3 },
          },
        ],
        responses: answers(200, {
          type: 'object',
          properties: { count: { type: 'integer' } },
          required: ['count'],
        }),
      },
    },
    '/busy': { get: { responses: answers(200, { type: 'object', properties: {} }) } },
    '/notes': {
      get: { security: signedIn, responses: answers(200, { type: 'array', items: ref('Note') }) },
      post: {
        security: signedIn,
        requestBody: { required: true, ...json(ref('NewNote')) },
        responses: answers(201, ref('Note')),
      },
    },
    '/notes/{id}': {
      get: { security: signedIn, parameters: id, responses: answers(200, ref('Note')) },
      delete: { security: signedIn, parameters: id, responses: answers(204) },
    },
    '/changes': {
      get: {
        security: signedIn,
        responses: {
          200: { description: 'Each change', content: { 'text/event-stream': { schema: {} } } },
          default: { description: 'Refused', ...json(ref('Problem')) },
        },
      },
    },
    '/weather': {
      post: {
        parameters: [
          { name: 'day', in: 'query', schema: { type: 'string', pattern: '^[0-9]{4}-[0-9]{2}$' } },
        ],
        requestBody: { required: true, ...json(ref('Place')) },
        responses: answers(200, { type: 'object', properties: {} }),
      },
    },
    '/sign-out': { post: { responses: answers(204) } },
  },
  components: {
    securitySchemes: { session: { type: 'apiKey', in: 'cookie', name: '__Host-session' } },
    schemas: {
      NewNote: {
        type: 'object',
        properties: { text: { type: 'string', minLength: 1, maxLength: 50 } },
        required: ['text'],
      },
      Note: {
        allOf: [
          ref('NewNote'),
          { type: 'object', properties: { id: { type: 'integer' } }, required: ['id'] },
        ],
      },
      Place: {
        type: 'object',
        properties: {
          town: { type: 'string', minLength: 1 },
          near: { type: 'array', items: { type: 'string' } },
        },
        required: ['town'],
        additionalProperties: false,
      },
      Problem: { type: 'object', properties: { title: { type: 'string' } }, required: ['title'] },
    },
  },
}

/**
 * The place a request names, if it is one; with `nulls`, a null is its field left out, and
 * with `numbers`, a town may be one.
 */
function placeOf(sent, { nulls, numbers }) {
  try {
    const place = JSON.parse(sent)
    const near = nulls ? (place.near ?? undefined) : place.near
    const known = Object.keys(place).every((key) => key === 'town' || key === 'near')
    const listed =
      near === undefined || (Array.isArray(near) && near.every((one) => typeof one === 'string'))
    const named = typeof place.town === 'string' && place.town !== ''
    const right = named || (numbers && typeof place.town === 'number')
    return known && listed && right ? place : null
  } catch {
    return null
  }
}

/** The notes API, right in every way, or with each of the holes named in `holes`. */
async function notesApi(...holes) {
  const has = (hole) => holes.includes(hole)
  const sessions = new Set(['ann', 'ben'])
  const notes = new Map()
  let last = 0
  let asked = 0
  const server = createServer((request, response) => {
    asked++
    // A connection that is cut now and then, as a busy machine does.
    if (has('drops') && asked % 100 === 0) return request.socket.destroy()
    const chunks = []
    request.on('data', (chunk) => chunks.push(chunk))
    request.on('end', async () => {
      if (has('slow')) await sleep(1500)
      if (has('lag')) await sleep(40)
      const send = (status, body) => {
        response.writeHead(status, {
          'Content-Type': 'application/json',
          'X-Content-Type-Options': 'nosniff',
          'Referrer-Policy': 'same-origin',
          ...(has('version') ? { 'X-Powered-By': 'Notes/1.2' } : {}),
        })
        response.end(status === 204 ? undefined : JSON.stringify(body))
      }
      const refuse = (status, title = 'No') => send(status, { title })
      const url = new URL(request.url, 'http://localhost')
      const { pathname } = url
      const [, one] = /^\/notes\/([1-9]\d{0,8})$/.exec(pathname) ?? []
      const owner = /(?:^|; )session=(\w+)/.exec(request.headers.cookie ?? '')?.[1]
      const method = request.method
      // As PHP's own server does with a method it doesn't know.
      if (method === 'QUERY') return refuse(501)
      // As a check on a write's origin does, before anything else is looked at.
      if (has('origin') && request.headers.origin !== 'http://localhost') return refuse(403)
      const paths = ['/count', '/busy', '/changes', '/notes', '/weather', '/sign-out']
      const known = paths.includes(pathname) || one

      if (!known) return refuse(404)
      if (has('options') && method === 'OPTIONS') return send(204)
      if (pathname === '/busy') {
        if (method !== 'GET') return refuse(405)
        return has('busy') ? refuse(429) : send(200, {})
      }
      if (pathname === '/count') {
        if (method !== 'GET') return refuse(405)
        const from = url.searchParams.getAll('from').filter((one) => one !== '' || !has('nulls'))
        // A list joined by commas, of which a server reads the first given and no other.
        const given = url.searchParams.get('hours') ?? ''
        const hours = given === '' && has('nulls') ? [] : given.split(',')
        const listed = hours.length <= 3 && hours.every((one) => /^-?\d+$/.test(one))
        if (url.searchParams.has('hours') && !listed) return refuse(400)
        if (from.length > 1 || (from.length === 1 && !/^-?\d+$/.test(from[0]))) {
          const trace = 'at /srv/notes/count.js:12:3'
          return refuse(400, has('error-detail') ? trace : undefined)
        }
        if (has('server-error') && Number(from[0]) < 0) return refuse(500)
        return send(200, { count: notes.size })
      }
      if (pathname === '/weather') {
        if (method !== 'POST') return refuse(405)
        if (!request.headers['content-type']?.startsWith('application/json')) return refuse(415)
        const day = url.searchParams.getAll('day')
        const dated = day.every((one) => /^\d{4}-\d{2}$/.test(one) || (one === '' && has('nulls')))
        if (day.length > 1 || !dated) return refuse(400)
        const takes = { nulls: has('nulls'), numbers: has('numbers') }
        const place = placeOf(Buffer.concat(chunks).toString('utf8'), takes)
        // The service it asks is down.
        return place ? (has('weather') ? send(200, {}) : refuse(503)) : refuse(400)
      }
      if (pathname === '/changes') {
        if (method !== 'GET') return refuse(405)
        if (!sessions.has(owner) && !has('open-stream')) return refuse(401)
        // It never ends: a run that waited for that would try little else.
        response.writeHead(200, {
          'Content-Type': 'text/event-stream',
          'X-Content-Type-Options': 'nosniff',
          'Referrer-Policy': 'same-origin',
        })
        const ping = setInterval(() => response.write('event: ping\ndata: {}\n\n'), 1000)
        return response.on('close', () => clearInterval(ping)).write(': open\n\n')
      }
      if (pathname === '/sign-out') {
        if (method !== 'POST') return refuse(405)
        sessions.delete(owner)
        return send(204)
      }
      if (!(one ? ['GET', 'DELETE'] : ['GET', 'POST']).includes(method)) return refuse(405)
      const open = has('open') && method === 'GET' && !one
      if (!sessions.has(owner) && !open) return refuse(401)
      if (one) {
        // One nobody made, which only a run told of it finds.
        if (has('known') && one === '424242' && method === 'GET') {
          return send(200, { id: 424242, text: 'Known' })
        }
        const note = notes.get(Number(one))
        if (!note || (note.owner !== owner && !has('others'))) return refuse(404)
        if (method === 'GET') return send(200, note.shown)
        if (!has('undeleted')) notes.delete(Number(one))
        return send(204)
      }
      if (method === 'GET') {
        return send(
          200,
          [...notes.values()].filter((n) => n.owner === owner).map((n) => n.shown),
        )
      }
      let body
      try {
        body = JSON.parse(Buffer.concat(chunks).toString('utf8'))
      } catch {
        return refuse(400)
      }
      const text = body?.text
      const right = typeof text === 'string' && text.length > 0 && [...text].length <= 50
      if (!right && !(has('unchecked') && typeof text === 'string')) return refuse(422)
      const shown = { id: ++last, text, ...(has('extra-field') ? { ownerEmail: 'a@b.c' } : {}) }
      notes.set(last, { owner, shown })
      return send(201, shown)
    })
  })
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve))
  return {
    url: `http://localhost:${String(server.address().port)}`,
    asked: () => asked,
    close: () => server.close(),
  }
}

const work = await mkdtemp(path.join(tmpdir(), 'test-e2e-api-'))
const spec = path.join(work, 'openapi.json')
await writeFile(spec, JSON.stringify(DOCUMENT))
const said = []

const attack = async (holes, { ending = () => {}, ...options } = {}) => {
  const api = await notesApi(...holes)
  try {
    return await attackApi({
      spec,
      url: api.url,
      users: { visitor: {}, ann: { Cookie: 'session=ann' }, ben: { Cookie: 'session=ben' } },
      peers: ['ann', 'ben'],
      cookies: { '__Host-session': 'session' },
      endsSession: ['POST /sign-out'],
      seconds: 8,
      workers: 2,
      log: (line) => said.push(line),
      ...options,
    })
  } finally {
    await ending(api)
    api.close()
  }
}
/** A problem line that starts with the rule and names the operation. */
const has = (problems, rule, operation, user) =>
  ok(
    problems.some(
      (line) =>
        line.startsWith(`${rule}: `) &&
        line.split(' — ')[0].includes(operation) &&
        line.split(' — ')[0].includes(user),
    ),
    `no ${rule} on ${operation} as ${user} in:\n${problems.join('\n')}`,
  )

const cases = {
  'a sound API has no problem': async () => deepStrictEqual(await attack([]), []),
  'a connection cut now and then is no problem': async () =>
    deepStrictEqual(await attack(['drops'], { users: { visitor: {} }, peers: [] }), []),
  "a run that can't finish says why, once every user's has ended": async () => {
    // No request can carry such a header, so ann's run is over long before ben's.
    const users = { ann: { Cookie: 'session=ann\n' }, ben: { Cookie: 'session=ben' } }
    let later = 0
    const ending = async (api) => {
      const before = api.asked()
      await sleep(1000)
      later = api.asked() - before
    }
    await rejects(attack(['lag'], { users, ending }), /couldn't finish as ann/)
    deepStrictEqual(later, 0, 'requests still came after the attack had ended')
  },
  'each hole is found': async () => {
    const holes = ['server-error', 'open', 'extra-field', 'unchecked', 'error-detail', 'version']
    const more = ['open-stream', 'busy', 'others', 'undeleted']
    // Longer, as the last holes only show once a run gets to asking one thing after another.
    const problems = await attack([...holes, ...more], { seconds: 30 })
    has(problems, 'not_a_server_error', 'GET /count', 'visitor')
    has(problems, 'error-detail', 'GET /count', 'visitor')
    has(problems, 'ignored_auth', 'GET /notes', 'visitor')
    has(problems, 'ignored_auth', 'GET /changes', 'visitor')
    has(problems, 'response_schema_conformance', 'POST /notes', 'ann')
    has(problems, 'negative_data_rejection', 'POST /notes', 'ann')
    has(problems, 'object_level_authorization', 'GET /notes/{id}', 'ann')
    has(problems, 'use_after_free', 'Stateful tests', 'ann')
    has(problems, 'turned-away', 'GET /busy', 'visitor')
    has(problems, 'version-header', 'GET /busy', 'visitor')
    ok(
      said.some((line) => line.includes('curl')),
      'no request to repeat was logged',
    )
  },
  'a problem let be, with its reason, is left out': async () =>
    deepStrictEqual(
      await attack(['server-error', 'busy'], {
        users: { visitor: {} },
        peers: [],
        allow: [
          { rule: 'not_a_server_error', operation: 'GET /count', reason: 'Known.' },
          { rule: 'not_a_server_error', operation: 'Stateful tests', reason: 'The same.' },
          { rule: 'turned-away', operation: 'GET /busy', reason: 'It is always busy.' },
        ],
      }),
      [],
    ),
  'what every request carries signs nobody in': async () => {
    const headers = { Origin: 'http://localhost' }
    const users = { visitor: {}, ann: { Cookie: 'session=ann' } }
    deepStrictEqual(await attack(['origin'], { users, headers, peers: [] }), [])
    const problems = await attack(['origin', 'open'], { users, headers, peers: [] })
    has(problems, 'ignored_auth', 'GET /notes', 'ann')
  },
  'nothing given is a value left out only for a server said to take it so': async () => {
    const holes = ['weather', 'nulls']
    const users = { visitor: {} }
    deepStrictEqual(await attack(holes, { users, peers: [], emptyIsLeftOut: true }), [])
    const problems = await attack(holes, { users, peers: [] })
    has(problems, 'negative_data_rejection', 'POST /weather', 'visitor')
  },
  'a list that may be nothing is still a list': () => {
    const typeOf = (schema) => {
      const operation = { parameters: [{ name: 'q', in: 'query', schema }], responses: {} }
      const { paths } = openRequests({ paths: { '/notes': { get: operation } } }, true)
      return paths['/notes'].get.parameters[0].schema.type
    }
    deepStrictEqual(typeOf({ type: 'array' }), ['array', 'string'])
    deepStrictEqual(typeOf({ type: ['array', 'null'] }), ['array', 'null', 'string'])
    deepStrictEqual(typeOf({ type: 'string' }), ['string'])
    deepStrictEqual(typeOf(ref('Hours')), undefined)
  },
  'most requests carry a value given for a parameter': async () => {
    const asked = []
    const log = (line) => asked.push(line)
    const users = { visitor: {}, ann: { Cookie: 'session=ann' } }
    const knownValues = { 'path.id': [424242] }
    deepStrictEqual(await attack(['known'], { users, peers: [], knownValues, log }), [])
    ok(!asked.join(' ').includes('GET /notes/{id}'), asked.join(' '))
  },
  'an operation is made to work by its own method alone': async () => {
    const lines = []
    const log = (line) => lines.push(line)
    deepStrictEqual(await attack(['options'], { users: { visitor: {} }, peers: [], log }), [])
    ok(/only ever refused: .*POST \/weather/.test(lines.join(' ')), lines.join(' '))
  },
  'a run that signs itself out says so': async () => {
    const users = { ann: { Cookie: 'session=ann' } }
    has(await attack([], { users, peers: [], endsSession: [] }), 'signed-out', '*', 'ann')
  },
  'however short the run, every request made for an operation is sent': async () => {
    const options = { users: { visitor: {} }, peers: [], seconds: 2 }
    // One near the end of those made for it finds this, and no operation goes untried.
    const problems = await attack(['weather', 'numbers', 'lag'], options)
    has(problems, 'negative_data_rejection', 'POST /weather', 'visitor')
    deepStrictEqual(problems.length, 1)
  },
  'a server too slow to be sent them all is a problem': async () => {
    const options = { users: { visitor: {} }, peers: [], seconds: 2, listSeconds: 5 }
    const problems = await attack(['slow'], options)
    has(problems, 'not-tried', '*', 'visitor')
    deepStrictEqual(problems.length, 1)
  },
  'only a server on this machine is attacked': () =>
    rejects(attackApi({ spec, url: 'https://notes.example.com' }), /only attacks a server on this/),
  'what is let be needs a reason, a rule and an operation there is': async () => {
    const url = 'http://localhost:1'
    const allow = (one) => attackApi({ spec, url, allow: [one] })
    const operation = 'GET /count'
    await rejects(allow({ rule: 'turned-away', operation, reason: ' ' }), /without a reason/)
    await rejects(allow({ rule: 'made-up', operation, reason: 'Why.' }), /isn't one of/)
    await rejects(
      allow({ rule: 'turned-away', operation: 'GET /none', reason: 'Why.' }),
      /has no operation 'GET \/none'/,
    )
    await rejects(attackApi({ spec, url, leaveOut: { [operation]: '' } }), /without a reason/)
    await rejects(attackApi({ spec, url, endsSession: ['POST /none'] }), /has no operation/)
  },
  "an answer's objects are closed, and a request's are not": () => {
    const { components, paths } = closeAnswers(DOCUMENT)
    const { schemas } = components
    deepStrictEqual(schemas.NewNote, DOCUMENT.components.schemas.NewNote)
    deepStrictEqual(paths['/notes/{id}'].get.responses[200].content['application/json'].schema, {
      $ref: '#/components/schemas/Note.answer',
    })
    // The parts stay open, each knowing only its own fields, and the whole is closed.
    deepStrictEqual(schemas['Note.answer'].unevaluatedProperties, false)
    deepStrictEqual(schemas['Note.answer'].allOf[0], { $ref: '#/components/schemas/NewNote.part' })
    deepStrictEqual('additionalProperties' in schemas['Note.answer'].allOf[1], false)
    deepStrictEqual('additionalProperties' in schemas['NewNote.part'], false)
    deepStrictEqual(schemas['Problem.answer'].additionalProperties, false)
  },
  "a request's read-only fields are left out, and an answer's are not": () => {
    const link = { type: 'string', readOnly: true }
    const Note = { required: ['link'], properties: { link, text: { type: 'string' } } }
    const operation = { requestBody: json(ref('Note')), responses: { 200: json(ref('Note')) } }
    const document = { paths: { '/notes': { post: operation } }, components: { schemas: { Note } } }
    const fields = (emptyIsLeftOut) => {
      const { schemas } = openRequests(closeAnswers(document), emptyIsLeftOut).components
      deepStrictEqual(Object.keys(schemas['Note.answer'].properties), ['link', 'text'])
      deepStrictEqual(schemas.Note.required, [])
      return schemas.Note.properties
    }
    deepStrictEqual(fields(false), { text: { type: 'string' } })
    deepStrictEqual(fields(true), { text: { anyOf: [{ type: 'string' }, { type: 'null' }] } })
  },
}

let failed = 0
const waiting = Object.entries(cases)
const runCases = async () => {
  for (let next = waiting.shift(); next; next = waiting.shift()) {
    const [name, run] = next
    try {
      await run()
      console.log(`ok    ${name}`)
    } catch (error) {
      failed++
      console.log(`FAIL  ${name}\n${error.stack}`)
    }
  }
}
// An attack is up to three Schemathesis runs, each busy on a processor of its own. More at
// once than there is room for, and their seconds pass before they have sent much. A job on
// a self-hosted runner sees every processor, and is told its share of them in CI_CPUS.
const cpus = Number(process.env.CI_CPUS) || availableParallelism()
const atOnce = Math.max(1, Math.floor(cpus / 4))
await Promise.all(Array.from({ length: atOnce }, runCases))
await rm(work, { recursive: true, force: true })
process.exit(failed > 0 ? 1 : 0)
