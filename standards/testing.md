# Testing

What every project tests, how it tests it, and where each stack keeps and runs its tests.

## Layout

| Stack | Tests live in | Runner and shared setup | CI |
| --- | --- | --- | --- |
| Vue or React, and TypeScript | `src/__tests__/`, named `*.spec.ts` (`*.spec.tsx` for a React component) | Vitest, configured inside `vite.config.ts` with `test/web`'s `vitestDefaults` | `web.yml` |
| Go | Beside the code, named `*_test.go` | `go test` | `go.yml` |
| PHP | `tests/`, in the suites the project's `phpunit.xml` names | PHPUnit or Pest, on a copy of `test/php/phpunit.xml.dist` | `php.yml` |
| Python | `tests/`, named `test_*.py` | pytest with pytest-cov, from the project's dev requirements | `python.yml` |
| End-to-end | `e2e/` | Playwright, with `test/e2e`'s `playwrightDefaults` and axe from `test/a11y` | `e2e.yml` |
| C# (Dalamud plugins) | A test project beside the plugin | xUnit v3 | `dotnet.yml` |
| PowerShell | `tests/`, in the folder of what they test, named `<Name>.Tests.ps1` | Pester 6, pinned, run by `test/pwsh/Invoke-PesterSuite.ps1` (`task shared:test:pwsh`) | `pwsh.yml` |

- `task test` runs every suite in the repo, and `task check` runs them with the rest of what CI runs (see [docs-and-agents.md](docs-and-agents.md)). [CI]
- `task check` starts the steps that don't depend on each other at once, with `task --parallel --output prefixed` (lint, the vulnerability checks and the unit tests, typically), so each line names its step; the steps that need them (the build, the end-to-end suite, a generated-code diff) follow in order. CI runs the same steps as separate jobs already. [review]
- A task that two of those parallel steps depend on and that writes files (a frontend build both lint and the tests need, say) has `run: once`, so the second step waits for the first's run instead of starting its own over the same output folder. [review]
- An end-to-end suite that starts its own server first checks that nothing already answers on its port, and stops with that message if something does: a server left from another run would otherwise answer the tests with its own data and sessions. It also fails setup when its server doesn't come up, and keeps the server's output in a log file. [review]

## Every stack

- Every change ships with its tests, small features included. [review]
- Every bug fix lands with a test that fails without it: write the test first and watch it fail. [review]
- Each project's coverage floor sits a little under its current numbers, and CI fails below it: `test/web` sets Vitest's thresholds, `test/php/coverage-check.php` reads PHPUnit's report (pcov in CI), `go.yml` runs `test/go/Test-CoverageFloor.ps1`, `python.yml` holds pytest-cov to the floor in `pyproject.toml`, and `pwsh.yml` holds the Pester suites to its `coverage-floor`. [CI]
- `task check` holds the same floors locally, with the same numbers CI passes: Vitest's run with coverage, PHPUnit with coverage and `coverage-check.php`, `task shared:go:coverage` for each Go module (`DIR=backend FLOOR=62.5 EXCLUDE=... COVERPKG=...`, as its `go.yml` call has them), `task shared:python:test`, and `task shared:test:pwsh FLOOR=...`. [review]
- A floor only rises: when a change drops coverage under it, add tests, never lower the floor. [review]
- Sign-in and passkeys, permissions, migrations, imports, and deploy and rollback hold a higher bar than the floor, since mistakes there cost most. [review]
- Generated code (sqlc, OpenAPI types) and startup wiring stay out of the coverage count. [review]
- Tests run through real HTTP handlers on a real SQLite database built from the committed schema or the real migrations, in memory or in a scratch file, not through mocks. [review]
- Status codes, error bodies, auth and anything that crosses layers are tested over HTTP. [review]
- Tests exercise the real code, never a copy of it written inside the spec. [review]
- Failure paths use real errors: a real SQLite UNIQUE violation, not a hand-built one. [review]
- Whatever the code relies on the driver for (pragmas, `BEGIN IMMEDIATE`, cancellation, a `DATETIME` timestamp reading back into a `time.Time` in the stored form, a `DATE` round-tripping through the `Date` type) is tested against the real driver. [test]
- Fake only what leaves the app (outside APIs, mail, identity providers, subprocesses such as ffmpeg), and swap the fake in before the first request. [review]
- A crypto flow such as WebAuthn runs as a full ceremony through the real verifier, answered by a fake authenticator that holds a real key. [test]
- Each HTTP test starts clean: a fresh database, a blank environment, an empty session store, and its own client address so rate limiters don't collide. [test]
- Sign-in tests use a test browser that keeps only the cookies the server set. [test]
- Every new or changed endpoint gets HTTP tests for its success path, its 400s, 401, 403 and 404, ownership (one user can't read, change or delete another's data), and what lands in the database. [review]
- HTTP tests check each response against the committed OpenAPI spec, and a front-end spec checks that every API path it calls exists there (see [api-and-realtime.md](api-and-realtime.md)). [test]
- A list of values kept in more than one place (an enum copied into a plugin, setting names, the front end's option lists) is held together by a test that fails when the copies differ. [test]
- Tests give the same result in any time zone and across a clock change: Vitest pins `TZ=UTC`, a helper pins a fixed-offset zone when a test's window crosses a DST change, and backend suites that handle dates also run under a non-UTC zone. [test]
- Every new setting gets a default, a validation check, and a test that a bad value is refused. [test]
- A cached response gets a test that writes, then reads, and expects the fresh data. [test]
- A new gate is proven by planting a violation and watching it fail. [review]
- A test that waits for something to happen checks again until it holds, within a budget fit for a CI job: five seconds in a unit spec, `test/web`'s `waitTimeout`. It never waits at a library's own default timeout (`vi.waitFor`'s second) and never sleeps a fixed time, since a CI job's thread can get far less of a CPU than a desk's for a second at a time, and a wait that passes costs only the time it took. [review]
- Tests that wait or time something pass at a CI job's share of the CPUs before the change is done: `task shared:ci:share` runs `task test`, or the command after `--`, with the CPUs a job on the self-hosted runners has and its tools sized to them, so a test that passes only with a desk's spare CPUs fails there first. [review]
- Passing checks are necessary, not sufficient: run the app on a throwaway database and use the changed behavior, reading the result from the page, not the console. [review]
- A mechanical refactor is done by script and checked by script: method bodies byte-identical, spec paths and schemas unchanged. [review]
- A CSS refactor is checked with a computed-style walk over every route, signed in and out, before and after. [review]

## Vitest (Vue, React and TypeScript)

- Specs live in `src/__tests__/`, named `*.spec.ts` (`*.spec.tsx` for a React component), never beside the code. [review]
- The Vitest config lives inside `vite.config.ts`, as `test: vitestDefaults({ ... })` from the shared `test/web` preset, and adds only the include, the floor and a setup file. [review]
- The preset sets jsdom, runs every spec with `TZ=UTC` and with a `Date.now` that never steps back (`test/web/clock.js`, loaded in every test worker), since Vue drops a test's click stamped from a wall clock that has stepped back since the listener was attached, puts mocks and stubbed globals back after each test, measures v8 coverage over all of `src`, runs a worker for each CPU but one of a CI job's share when `CI_CPUS` gives it, and makes `waitTimeout` `expect.poll`'s default, so a project doesn't restate any of that. [CI]
- A spec waits for what the app does in its own time (a list opening, a request answered, a route followed) with `soon()` from `test/web/wait.js` or with `expect.poll`, both at `waitTimeout`; a `vi.waitFor` or `vi.waitUntil` names its own timeout. [lint: ESLint no-restricted-syntax]
- Tests that need a DOM run on jsdom, the preset's default; a suite with no DOM test passes `environment: 'node'`. [review]
- The setup file stands in only for browser APIs jsdom lacks. [review]
- A React app's specs use the same preset and the same rules; only the mounting library differs. [review]
- Specs import `describe`, `it`, `expect` and `vi` from `vitest` (`globals: false`) and type-check under their own `tsconfig.vitest.json`, so app code stays free of Node types. [CI]
- That file lists the app's own config first and `lint/web`'s base after it, which adds Node's types and takes in the specs the app config leaves out: `"extends": ["./tsconfig.app.json", "@jwill89/lint-web/tsconfig.vitest.json"]`. `web.yml` fails an app with Vitest specs that has no such file, or one that leaves a spec out, then type-checks the specs with it (vue-tsc where the app has it, else tsc); `task shared:web:specs` runs the same locally. [CI]
- An app with one `tsconfig.json` does the same with that file: its `tsconfig.json` leaves the specs out (`"exclude": ["src/__tests__"]`), so the app's own check never sees Node's types, and its `tsconfig.vitest.json` is `"extends": ["./tsconfig.json", "@jwill89/lint-web/tsconfig.vitest.json"]` with `"include": ["src/**/*.ts"]`. [CI]
- `task shared:update` writes `tsconfig.vitest.json` where it is missing, extending `tsconfig.app.json` (or the lone `tsconfig.json`) and then the base, or adds the base to an `extends` that lacks it, and names what it can't put right; `task shared:web:specs -- --fix` does the same at any time. [review]
- Component and view specs mount with `@vue/test-utils` and fake the server at one seam: a stubbed `fetch`, a mocked `useApi`, or a `stubApi` that fails the test on any call it didn't declare. [review]
- Module-level state is reset in `beforeEach`. [review]
- Every new composable, component and view gets a spec that covers the states and error paths a user can reach, not only the happy path. [review]
- An interactive component is driven the way a user drives it. [review]
- A component spec runs axe on what the component renders (see [accessibility.md](accessibility.md)); `test/a11y` runs only in Playwright, so the spec brings its own. [review]
- Where jsdom can't compute a CSS behavior, such as container-query units, the spec asserts the stylesheet source instead. [test]

## Go

- CI runs `go test -race -shuffle=on ./...` with a coverage profile and the floor, through `go.yml`. [CI]
- The race detector stays on for every package that serves requests, runs goroutines or holds shared state: it finds two goroutines touching the same data, which a test without it passes over. [review]
- Only a package whose tests do one thing at a time, and which the detector makes slow, such as a database package that migrates an empty file for each test, goes in `go.yml`'s `race-except`, with a comment there saying why. Its line names the package's tests that do several things at once, which stay under the detector; a new test of that kind is added to the line in the same change. [review]
- On the self-hosted runners a job's `GOMAXPROCS` is its share of the CPUs, so `go test` runs that many packages at once, and each package that many parallel tests; a project sets neither `-p` nor `-parallel` above it. [review]
- Locally `go test ./...` is enough, since the race detector needs gcc. [review]
- What reads bytes or text from outside the app (an uploaded picture, a page or a feed, a file format of its own, a WebSocket message) has a fuzz test: `FuzzXxx` in the package's `fuzz_test.go`, starting from real or made samples and checking what the reader promises (bounds, valid text, which error it refuses with), not only that it doesn't panic. `go test` runs the samples with the other tests, and the project's weekly workflow calls `fuzz.yml`, which makes up input for a time (`task shared:go:fuzz` here). An input that broke one is committed in `testdata/fuzz` with the fix. [CI]
- Decisions ("what should happen") live in pure functions, apart from the code that carries them out, so they test without the outside service; test them table-driven. [review]
- Tests that need a migrated database copy one that a shared test package migrates once per test binary; only the database package's own tests migrate step by step. [review]

## PHP

- PHPUnit, and Pest, which reads the same file, fail on any warning, deprecation or notice, PHPUnit's own included, as `test/php/phpunit.xml.dist` sets. [CI]
- A project copies that file to its `phpunit.xml` and sets only its suites and `<source>`, since PHPUnit can't extend another config. [review]
- `#[CoversClass]` lists every class a test really checks, since coverage is credited only to listed classes; a trait is listed with `#[CoversTrait]`. [review]

## Python (pytest)

- Tests live in `tests/`, named `test_*.py`, and run with pytest; pytest and pytest-cov are pinned in the project's dev requirements like every other package ([packages.md](packages.md#python)). [review]
- The floor is `fail_under` under `[tool.coverage.report]` in `pyproject.toml`, and `source` under `[tool.coverage.run]` names the app's package. coverage.py reads that config for the local run and CI alike, so the floor is one number in one place, where Go's is a `go.yml` input because `go test` has no config file. `python.yml` and `task shared:python:test` fail when either is missing (`test/python/coverage_floor.py`), then run `pytest --cov`. [CI]
- Coverage counts lines in the app's package. Its startup wiring (the WSGI entry point) and dev tools stay out of the count, through `omit` or by sitting outside `source`. [review]
- A web app is tested over HTTP through its framework's test client (Flask's `test_client()`), each response checked against the committed OpenAPI spec (openapi-core, from the dev requirements). [test]
- Locally, `task shared:python:test` holds the floor as CI does, and `task shared:python:lint` runs the same lint and type checks. [review]
- Python scripts in a project that isn't a Python project (a data script beside a Go service) have no tests, no floor and no `python.yml` call of their own, and aren't linted with ruff or mypy: only their requirements are watched, by Dependabot and OSV-Scanner ([packages.md](packages.md#python)). [review]

## End-to-end (Playwright)

- Each site's basic suite opens every main page by its address and checks that it shows its data. [test]
- Every main page loads with no page error and no CSP refusal, and passes axe as [accessibility.md](accessibility.md#target-and-checks) sets the bar. [test]
- A fixture every spec uses runs `test/e2e`'s `watchSecurity` on the page and expects `problems()` empty at the end: every page and API answer the specs see is held to the headers [security.md](security.md#headers-and-csp) asks for, names no server software or version, shows no error's detail or private network address, and sets no cookie a script can read or another site can send. A rule a project can't meet is passed over by name with its reason (`skip`), as is a cookie its own script reads (`scriptCookies`). [test]
- One more spec runs the key user flow. [review]
- A site with an API is attacked in CI: `test/e2e`'s `attackApi` has Schemathesis send every operation in the OpenAPI document each request made to break one of its rules, then thousands at random, as a visitor and as each kind of user, two of them each other's `peers` where accounts have things of their own. It runs from a Playwright config of its own (`playwright.api.config.ts`, `npm run test:api`, `e2e.yml`'s `api-script`), on a server and database of its own, reaches no outside service, and fails on a server error (a 502, 503 or 504 says a service it needs is away, and isn't one), a missing sign-in check, another account's object, an undocumented field, input the document rules out, or an error's detail. What is right as it is goes in `allow` with the reason, and a run that was signed out, turned away or too slow to send them all fails too. [CI]
- CI runs the suite through `e2e.yml`, after the backend and front-end jobs pass (the caller's `needs:`). [CI]
- Specs find elements by role and label (`getByRole`, `getByLabel`), never by a Bulma, PrimeVue or Tailwind class, so they test what assistive technology sees and still pass when an app swaps in the component kit. [review]
- The suite runs the real built app (the real binary, or PHP served through the production routing so pages get the real CSP) on a throwaway database in the OS temp folder, built by the migrations and seeded. A Python app may run under its framework's own server for the suite, since gunicorn has no Windows build and the framework serves the same app, headers and CSP; `e2e.yml` sets up its Python and `.venv` (`python-version-file`). [CI]
- The prepare script refuses any database path inside the checkout. [test]
- Anything that leaves the app, such as mail or an outside API, is dry-run. [review]
- The Playwright config spreads `test/e2e`'s `playwrightDefaults`: tests in `e2e/`, one worker in order, one retry in CI, a trace kept on failure, and the browser already installed (Edge locally on Windows, the runner's Chrome in CI). The one worker is because a suite's steps share one server and one database, so it holds locally too. [CI]
- A suite is checked for flakiness with `--repeat-each=5`, and every step tolerates the extra data a retry leaves behind. [review]
- A change to the key user flow updates its end-to-end spec in the same change. [review]

## PowerShell (Pester)

- Suites live in `tests/`, in the folder of what they test, named after it: `tests/repo/Invoke-NpmAudit.Tests.ps1` for `repo/Invoke-NpmAudit.ps1`. A helper they share is a module beside them, which the floor leaves out. [review]
- Pester is pinned to one exact version, and `task shared:test:pwsh` and `pwsh.yml` both run the suites through `test/pwsh/Invoke-PesterSuite.ps1`, which fails with the install command when that version is missing. [CI]
- The floor counts the commands the suites run in Pester's own process, across every PowerShell file the repo has but the suites and their helpers; `pwsh.yml`'s `coverage-floor` and the `FLOOR` the project's `task check` passes hold the same number. [CI]
- A suite runs the script in its own process (`& $script ...`), so its lines count, and starts a pwsh of its own only where a case needs one: an exit that must not reach the suite, an environment the script reads as it loads, a process's CPUs. [review]
- A module's calls to the outside world are faked at its seams with `Mock -ModuleName`, never through a switch the code keeps for tests: the deploy module's two transport functions, `Invoke-SshOnce` and `Invoke-SshStream`. [review]
- Shell bound for a host is replayed as root on a real Linux with systemd, never a container: WSL Ubuntu locally, GitHub's `ubuntu-24.04` in CI. Those suites carry the `RemoteShell` tag, cut a run off with a kill-once line (`kill -9 0`, the run in a process group of its own) at each point its record marks, and run it again. [review]

## C# (Dalamud plugins)

- Everything that doesn't touch the game lives in `Core/`, compiled into a test project with no Dalamud. [CI]
- The plugin's windows are drawn to pictures without the game, by a preview project that renders each one with stand-in data, and looked at before handover; CI builds that preview. [CI]
- CI builds the Windows-targeted plugin on Linux, through `dotnet.yml`. [CI]

## After a deploy

- The shared deploy module's smoke step fetches each listed URL after a deploy and rolls back on failure (see [deploy-and-ops.md](deploy-and-ops.md)). [module]
