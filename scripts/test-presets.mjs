/**
 * Loads every config and preset projects import from here, each from its own folder's
 * install (lint/web's and test/a11y's node_modules), and fails when one doesn't load or
 * exports nothing. Then lints lint/web's fixtures with its ESLint and Stylelint configs
 * and fails unless each reports exactly the findings listed below, each as an error,
 * type-checks its template fixtures against their own list, and type-checks a config that
 * imports every export through the package's declarations.
 * What `task presets` and CI's web job run.
 */
import { spawnSync } from 'node:child_process'
import { createRequire } from 'node:module'
import path from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'

const root = fileURLToPath(new URL('..', import.meta.url))
const webDir = path.join(root, 'lint', 'web')
const fixtures = path.join(webDir, 'fixtures')
const fromWeb = createRequire(path.join(webDir, 'package.json'))

/** A module of lint/web's own install, by package name. */
const fromWebInstall = (name) => import(pathToFileURL(fromWeb.resolve(name)).href)

/** A file of this repo, by its path from the root. */
const fromRepo = (file) => import(pathToFileURL(path.join(root, file)).href)

/** The Vitest preset with CI_CPUS set to `cpus` (or unset), as a CI job would read it. */
function vitestWith(m, cpus) {
  const saved = process.env.CI_CPUS
  if (cpus === undefined) {
    delete process.env.CI_CPUS
  } else {
    process.env.CI_CPUS = cpus
  }
  try {
    return m.vitestDefaults({ floor: { lines: 1 } })
  } finally {
    if (saved === undefined) {
      delete process.env.CI_CPUS
    } else {
      process.env.CI_CPUS = saved
    }
  }
}

/** The module the Vitest preset loads in every test worker for its clock. */
const clockFile = path.join(root, 'test', 'web', 'clock.js')

/**
 * What is wrong with Date.now once clock.js has run, read in a process of its own so this
 * one keeps the wall clock: it must have left the wall clock for the monotonic one.
 */
async function clockProblems() {
  const { execFileSync } = await import('node:child_process')
  const script = `
    const wall = Date.now
    await import(${JSON.stringify(pathToFileURL(clockFile).href)})
    const { performance } = await import('node:perf_hooks')
    const problems = []
    if (Date.now === wall) {
      problems.push('Date.now still reads the wall clock')
    }
    const gap = Date.now() - (performance.timeOrigin + performance.now())
    if (gap > 0 || gap <= -2) {
      problems.push('Date.now is ' + gap + ' ms from the monotonic clock')
    }
    console.log(JSON.stringify(problems))
  `
  return JSON.parse(execFileSync(process.execPath, ['--input-type=module', '-e', script], { encoding: 'utf8' }))
}

/** Whether an ESLint config's spec overrides hold the shared wait rule. */
function specsWait(m) {
  const rule = m.specWaitRules?.['no-restricted-syntax']
  return Boolean(rule) && m.default.some((c) => c.rules?.['no-restricted-syntax'] === rule)
}

/** Whether the Vue config's default export already holds every vueConventions rule. */
function holdsConventions(m) {
  return Object.keys(m.vueConventions.rules).every((rule) =>
    m.default.some((c) => c.rules?.[rule] === m.vueConventions.rules[rule]),
  )
}

const loads = [
  [
    'lint/web/eslint.js',
    (m) => Array.isArray(m.default) && m.vueConventions && holdsConventions(m) && m.tsStylistic && specsWait(m),
  ],
  ['lint/web/eslint-react.js', (m) => Array.isArray(m.default) && specsWait(m)],
  ['lint/web/eslint-js.js', (m) => Array.isArray(m.default) && Array.isArray(m.tseslint?.configs?.recommendedTypeChecked)],
  ['lint/web/prettier.js', (m) => m.default?.singleQuote === true],
  ['lint/web/stylelint.js', (m) => m.default && typeof m.paletteRules === 'function'],
  ['lint/web/stylelint-tailwind.js', (m) => Boolean(m.default)],
  ['test/a11y/index.js', (m) => typeof m.axeViolations === 'function' && m.WCAG_22_AA.length > 0],
  [
    'test/web/vitest.js',
    // The floor; expect.poll's wait; the clock in UTC; specs in .ts and .tsx; clock.js
    // loaded in every worker, the project's setup files left as they are; one worker for
    // each CPU a job is told it has but one, at least one; and Vitest's own count when
    // CI_CPUS is unset or not a whole number.
    (m) =>
      vitestWith(m).coverage.thresholds.lines === 1 &&
      vitestWith(m).expect.poll.timeout === m.waitTimeout &&
      m.waitTimeout >= 5000 &&
      vitestWith(m).env.TZ === 'UTC' &&
      vitestWith(m).include.includes('src/**/*.{test,spec}.{ts,tsx}') &&
      vitestWith(m).execArgv.join(' ') === `--import ${pathToFileURL(clockFile).href}` &&
      m.vitestDefaults({ setupFiles: ['src/setup.ts'] }).setupFiles.join('|') === 'src/setup.ts' &&
      vitestWith(m, '3').maxWorkers === 2 &&
      vitestWith(m, '1').maxWorkers === 1 &&
      !('maxWorkers' in vitestWith(m)) &&
      !('maxWorkers' in vitestWith(m, '0')) &&
      !('maxWorkers' in vitestWith(m, '2.5')) &&
      !('maxWorkers' in vitestWith(m, 'two')),
  ],
  ['test/e2e/playwright.js', (m) => m.playwrightDefaults.testDir === 'e2e'],
  [
    'test/e2e/security.js',
    (m) => typeof m.watchSecurity === 'function' && m.RULES.includes('csp'),
  ],
]

// What each ESLint config reports on its fixtures, as `file rule`. The fixtures' .d.ts
// files only stand in for packages lint/web doesn't install, so they aren't linted.
const eslintFixtures = [
  {
    config: 'lint/web/eslint.js',
    dir: 'vue',
    // As a project lists it: the base, then the stylistic rules.
    extra: (m) => [m.tsStylistic],
    expected: [
      'NewsCard.vue curly',
      'NewsCard.vue no-console',
      'NewsCard.vue vue/html-button-has-type',
      'NewsCard.vue vue/no-v-html',
      'NewsCard.vue vuejs-accessibility/alt-text',
      'label.ts @typescript-eslint/array-type',
      'label.ts @typescript-eslint/consistent-type-imports',
      'label.ts @typescript-eslint/naming-convention',
      'label.ts eqeqeq',
      'label.ts object-shorthand',
      'label.ts prefer-const',
      'wait.spec.ts no-restricted-syntax',
    ],
  },
  {
    config: 'lint/web/eslint-react.js',
    dir: 'react',
    extra: () => [],
    expected: [
      'Counter.tsx jsx-a11y-x/alt-text',
      'Counter.tsx no-console',
      'Counter.tsx react-hooks/exhaustive-deps',
    ],
  },
  {
    config: 'lint/web/eslint-js.js',
    dir: 'js',
    extra: () => [],
    expected: ['site.js curly', 'site.js eqeqeq', 'site.js no-console', 'site.js no-unused-vars'],
  },
]

const palette = [
  'color-named',
  'color-no-hex',
  'declaration-property-value-disallowed-list',
]

// What Stylelint reports, with the palette rule on and the token file's override as
// lint/web's README writes it.
const stylelintFixtures = [
  {
    extends: ['stylelint.js'],
    files: ['css/site.css', 'css/tokens.css', 'vue/NewsCard.vue'],
    expected: [
      'NewsCard.vue declaration-property-value-disallowed-list',
      'site.css color-named',
      'site.css color-no-hex',
      'site.css declaration-property-value-disallowed-list',
      'site.css selector-class-pattern',
    ],
  },
  {
    extends: ['stylelint.js', 'stylelint-tailwind.js'],
    files: ['css/tailwind.css'],
    expected: [],
  },
]

// What vue-tsc reports on fixtures/templates under tsconfig.app.json, as `file code name`,
// the name being the component, directive or property in question. Declared.vue and
// PassedOn.vue bind and name the same things rightly, so they report nothing, and
// UnknownPropLast.vue's unknown prop comes after attributes that are allowed, where
// TypeScript would stop at the first one it didn't know.
const templateFindings = [
  "NarrowModel.vue TS2322 'number | undefined'",
  "UnknownAttribute.vue TS2353 'missing'",
  "UnknownComponent.vue TS2339 'MissingCard'",
  "UnknownDirective.vue TS2339 'vMissing'",
  "UnknownProp.vue TS2353 'missing'",
  "UnknownPropLast.vue TS2353 'missing'",
]

/** The findings that differ from those expected, or none. */
function compare(found, expected) {
  const missing = expected.filter((f) => !found.includes(f))
  const extra = found.filter((f) => !expected.includes(f))
  return [...missing.map((f) => `missing ${f}`), ...extra.map((f) => `unexpected ${f}`)]
}

async function lintEslint({ config, dir, extra }) {
  const { ESLint } = (await fromWebInstall('eslint')).default
  const m = await fromRepo(config)
  const eslint = new ESLint({
    cwd: path.join(fixtures, dir),
    overrideConfigFile: true,
    overrideConfig: [{ ignores: ['**/*.d.ts'] }, ...m.default, ...extra(m)],
  })
  const results = await eslint.lintFiles(['.'])
  return results.flatMap((r) =>
    r.messages.map((msg) => {
      const finding = `${path.basename(r.filePath)} ${msg.ruleId ?? `(${msg.message})`}`
      return msg.severity === 2 ? finding : `${finding} (a warning)`
    }),
  )
}

async function lintStylelint({ extends: configs, files }) {
  const stylelint = (await fromWebInstall('stylelint')).default
  const { paletteRules } = await fromRepo('lint/web/stylelint.js')
  const { results } = await stylelint.lint({
    files: files.map((f) => path.join(fixtures, f).replaceAll('\\', '/')),
    configBasedir: webDir,
    config: {
      extends: configs.map((c) => path.join(webDir, c)),
      rules: paletteRules('Use a token: var(--x)'),
      overrides: [
        { files: ['**/tokens.css'], rules: Object.fromEntries(palette.map((rule) => [rule, null])) },
      ],
    },
  })
  return results.flatMap((r) =>
    r.warnings.map((w) => {
      const finding = `${path.basename(r.source)} ${w.rule}`
      return w.severity === 'error' ? finding : `${finding} (a warning)`
    }),
  )
}

/**
 * Each file a package's `exports` names, or one of its shipped scripts or tsconfigs takes in,
 * that is missing or that its `files` leaves out.
 */
async function unshipped(dir) {
  const { readFile, access } = await import('node:fs/promises')
  const ts = (await fromWebInstall('typescript')).default
  const pkg = JSON.parse(await readFile(path.join(root, dir, 'package.json'), 'utf8'))
  const exported = Object.values(pkg.exports)
    .flatMap((t) => (typeof t === 'string' ? [t] : Object.values(t)))
    .map((t) => t.replace(/^\.\//, ''))
  const imported = []
  for (const file of pkg.files.filter((f) => f.endsWith('.js'))) {
    const source = await readFile(path.join(root, dir, file), 'utf8')
    imported.push(...[...source.matchAll(/from '\.\/([^']+)'/g)].map((m) => m[1]))
  }
  for (const file of pkg.files.filter((f) => /^tsconfig.*\.json$/.test(f))) {
    const { config } = ts.readConfigFile(path.join(root, dir, file), ts.sys.readFile)
    imported.push(...(config.files ?? []).map((f) => f.replace(/^\.\//, '')))
  }
  const problems = []
  for (const file of new Set([...exported, ...imported])) {
    if (!pkg.files.includes(file)) {
      problems.push(`${file} is used but not in files`)
    }
    await access(path.join(root, dir, file)).catch(() => problems.push(`${file} is used but missing`))
  }
  return problems
}

/** What vue-tsc reports on fixtures/templates, each with the first name its message quotes. */
function templateErrors() {
  const vueTsc = fromWeb.resolve('vue-tsc/bin/vue-tsc.js')
  const project = path.join(fixtures, 'templates', 'tsconfig.json')
  const run = spawnSync(process.execPath, [vueTsc, '--noEmit', '--pretty', 'false', '-p', project], {
    cwd: webDir,
    encoding: 'utf8',
  })
  if (run.error) {
    throw run.error
  }
  // A message's later lines, its detail, are indented.
  const lines = `${run.stdout}${run.stderr}`.split(/\r?\n/).filter((line) => line && !line.startsWith(' '))
  return lines.map((line) => {
    const found = /^(?<file>.+?)\(\d+,\d+\): error (?<code>TS\d+): [^']*(?<name>'[^']*')/.exec(line)
    return found ? `${path.basename(found.groups.file)} ${found.groups.code} ${found.groups.name}` : line
  })
}

/** The type errors in fixtures/types, outside node_modules. */
async function typeErrors() {
  const ts = (await fromWebInstall('typescript')).default
  const host = { ...ts.sys, onUnRecoverableConfigFileDiagnostic: () => {} }
  const parsed = ts.getParsedCommandLineOfConfigFile(path.join(fixtures, 'types', 'tsconfig.json'), {}, host)
  if (!parsed) {
    return ['fixtures/types/tsconfig.json does not load']
  }
  const program = ts.createProgram({ rootNames: parsed.fileNames, options: parsed.options })
  const diagnostics = [...parsed.errors, ...ts.getPreEmitDiagnostics(program)].filter(
    (d) => !d.file?.fileName.includes('/node_modules/'),
  )
  return diagnostics.map((d) => {
    const text = ts.flattenDiagnosticMessageText(d.messageText, ' ')
    return d.file ? `${path.relative(webDir, d.file.fileName)}: TS${d.code} ${text}` : `TS${d.code} ${text}`
  })
}

let failed = 0

/** Prints a check's result, counting it as failed when it holds any problem. */
function report(name, problems) {
  if (problems.length === 0) {
    console.log(`ok    ${name}`)
    return
  }
  failed++
  console.error(`FAIL  ${name}:`)
  for (const problem of problems) {
    console.error(`        ${problem}`)
  }
}

/** Runs a check, counting a throw as its one problem. */
async function check(name, run) {
  try {
    report(name, await run())
  } catch (error) {
    report(name, [error instanceof Error ? error.message : String(error)])
  }
}

for (const [file, valid] of loads) {
  await check(file, async () => (valid(await fromRepo(file)) ? [] : ['it loads but exports something else']))
}
for (const fixture of eslintFixtures) {
  await check(`${fixture.config} on fixtures/${fixture.dir}`, async () =>
    compare(await lintEslint(fixture), fixture.expected),
  )
}
for (const fixture of stylelintFixtures) {
  await check(`${fixture.extends.join(' + ')} on ${fixture.files.join(', ')}`, async () =>
    compare(await lintStylelint(fixture), fixture.expected),
  )
}
for (const dir of ['lint/web', 'test/a11y']) {
  await check(`${dir} ships every file it exports or takes in`, () => unshipped(dir))
}
await check('lint/web/tsconfig.app.json on fixtures/templates', () => compare(templateErrors(), templateFindings))
await check('lint/web type declarations, from fixtures/types', typeErrors)
await check('test/web/clock.js gives Date.now the monotonic clock', clockProblems)

process.exit(failed ? 1 : 0)
