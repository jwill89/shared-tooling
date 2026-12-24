# shared-tooling

The lint, test, CI and deploy pieces a set of projects share, held by each project as a git submodule at `shared/`, and the standards they follow. This file says what is here and how a project uses it.

Folders are named `<purpose>/<target>`. A project uses only the folders for the stacks it has; the rest sit unused.

| Folder | What it holds | Used by |
| --- | --- | --- |
| [`lint/web`](lint/web/README.md) | `@jwill89/lint-web`: ESLint (Vue, with template accessibility, and React and plain-JavaScript variants), Prettier, Stylelint, base tsconfigs (the app, the Node side, the Vitest specs). Replaces the `eslint-config` submodule. | Every front end |
| [`lint/go`](lint/go/README.md) | The golangci-lint template and `golangci-sync`, which writes each module's `.golangci.yml` from it | Every Go module |
| `lint/php` | `phpstan.neon` (level 8), `php-cs-fixer-rules.php` (PER-CS 3.0), `rector-set.php` (dead code); `Invoke-TaintAnalysis.ps1`, which follows what a request brings to SQL, files and pages with Psalm (`psalm/`, on its own lock file), for `php.yml` and `task shared:php:taint` alike | The PHP projects |
| `lint/python` | `ruff.toml`: the ruff rules and formatter settings a project's `pyproject.toml` extends | Every Python project |
| `lint/dotnet` | `analyzers.props` and `.globalconfig`: the .NET analyzers and the C# code style, checked in the build | Every C# project |
| `lint/pwsh` | `PSScriptAnalyzerSettings.psd1`, and `Invoke-ScriptLint.ps1`, which runs it on every tracked script for `task` and CI alike | Every repo with scripts |
| `lint/markdown` | `markdownlint.jsonc` | Every repo |
| [`deploy/pwsh`](deploy/pwsh/README.md) | `SharedDeploy`, the PowerShell module the deploy scripts share: every deploy as one archive over one held SSH connection, through plink on Windows and OpenSSH elsewhere | Every deploy script |
| `test/web` | `vitest.js`: the Vitest settings, on jsdom in UTC, with a `Date.now` that never steps back (`clock.js`, loaded in every test worker), a coverage floor, workers for a CI job's share of the CPUs (`CI_CPUS`) and `expect.poll` waiting `waitTimeout`; `wait.js`: `soon()`, which waits `waitTimeout` (5 s) where `vi.waitFor` waits 1 s; `typecheck-specs.mjs`, which checks the specs' `tsconfig.vitest.json` and type-checks them, for `web.yml` and `task shared:web:specs` alike, or with `--fix` writes the file or adds the base to it | Every Vue or React front end |
| `test/a11y` | `@jwill89/test-a11y`: axe checks for Playwright at WCAG 2.2 AA | Every site with a UI |
| `test/e2e` | `playwright.js`: the Playwright settings, run in CI by `e2e.yml`; `security.js`: `watchSecurity`, a passive check of every answer a suite's pages get (headers, server versions, error detail, cookies); `api.js`: `attackApi`, which has Schemathesis attack every operation of the API, for `e2e.yml`'s `api-script` | Every site with a UI: each rollout adds a basic suite, with the security check in a fixture every spec uses, and one with an API the attack on it |
| `test/go` | `Test-CoverageFloor.ps1`, the floor for a Go coverage profile; `Invoke-GoCoverage.ps1`, which runs the tests and holds that floor, for `go.yml` and `task shared:go:coverage` alike; and `Invoke-GoFuzz.ps1`, which runs each fuzz test for a time, for `fuzz.yml` and `task shared:go:fuzz` alike | Every Go module |
| `test/php` | `coverage-check.php` (the floor for a clover report) and a base `phpunit.xml.dist` | The PHP projects |
| `test/python` | `coverage_floor.py`, which fails a run whose `pyproject.toml` sets no coverage floor or package, for `python.yml` and `task shared:python:test` alike | Every Python project |
| `test/pwsh` | `Invoke-PesterSuite.ps1`, which runs the repo's Pester suites (every `*.Tests.ps1`) on a pinned Pester and holds them to a coverage floor, for `pwsh.yml` and `task shared:test:pwsh` alike | Every repo with PowerShell suites |
| `repo` | `editorconfig` and `gitattributes`, copied in by `Sync-RepoFiles.ps1`, which also holds `CLAUDE.md` to its standard form; `Taskfile.yml`, the tasks every repo includes; `Update-SharedTooling.ps1` and `Test-SharedVersion.ps1`, which move a project to a release and check it stayed there; `Sync-RunsOn.ps1`, which writes and checks the `runs-on` lines that keep other repos' pull requests and Dependabot's branches off the self-hosted runners; `Test-ArtifactRetention.ps1`, which fails an artifact upload that doesn't say how long GitHub keeps it; `Update-ChangelogLinks.ps1`, which writes and checks the CHANGELOG's compare links; `Invoke-NpmAudit.ps1`, the npm audit of what a front end ships, honoring the `osv-scanner.toml` beside its lockfile, for `web.yml` and `task shared:web:audit` alike; `Invoke-VulnerabilityScan.ps1`, which scans every lockfile with OSV-Scanner, for `osv.yml` and `task shared:vuln` alike; `Test-PublicField.ps1`, which holds the API's answers to visitors to the project's `openapi.public.txt`, for `docs.yml` and `task shared:api:public` alike; `Invoke-DependencyCheck.ps1`, which lists the updates Dependabot would open and takes the in-range ones (`task shared:deps`, `task shared:deps:update`), raising npm's ranges with `npm-take-updates.mjs`; `Sync-DependabotAlerts.ps1`, which holds Dependabot's alerts to the `osv-scanner.toml` files (`task shared:deps:alerts`); `Invoke-Push.ps1`, which takes those updates, pushes and follows CI to its verdict (`task shared:push`); the modules the scripts share: `Utf8Output.psm1`, which reads git's, gh's and npm's output as UTF-8, `GoTool.psm1`, which builds a pinned Go tool once and keeps it, `Version.psm1`, which compares versions, reads npm ranges and finds the shared workflow refs, and `OsvScannerConfig.psm1`, which reads an `osv-scanner.toml`'s entries; `dependabot.example.yml` and `osv-scanner.example.toml` | Every repo |
| [`runner`](runner/README.md) | Self-hosted Actions runners on a Windows machine: `CiRunner.psm1` runs the scaler (`scaler/`), which starts a fresh container (`Dockerfile`) for each job GitHub assigns a repo, side by side up to a limit, in a WSL distro of its own (`setup-host.sh`) | The repos whose `CI_RUNNER` variable is set |
| `ci` | What the workflows share: `Invoke-CiCheck.ps1`, which runs each check and records it for the run's report; `Complete-CiReport.ps1` and `Merge-CiReport.ps1`, which build that report; `Get-CiReport.ps1`, which prints a run's report (`task shared:ci:report`); `Get-ChangedArea.ps1`, which says which of a repo's areas a change touches (`changes.yml`, `task shared:ci:changes`); `Invoke-NpmScript.ps1`, which runs a front end's npm scripts for `web.yml`, those joined by `+` at once; `Invoke-NpmInstallScript.ps1`, which runs the install scripts an install with the Font Awesome token left out, once the token is gone; and `Invoke-CiShare.ps1`, which runs a command with the CPUs a job on the self-hosted runners has (`task shared:ci:share`) | Every repo's CI |
| `.github/workflows` | Reusable workflows: `changes.yml`, `web.yml`, `e2e.yml`, `go.yml`, `fuzz.yml`, `php.yml`, `python.yml`, `dotnet.yml`, `pwsh.yml`, `docs.yml`, `osv.yml`, `report.yml`; and in `.github/actions`, `node-install`, the front end's install `web.yml` and `e2e.yml` share | Every repo's CI |
| [`standards`](standards/README.md) | The rules every project follows, by area, each marked with how it is checked; `README.md` is the index | Every repo's `CLAUDE.md` imports `@shared/standards/README.md` |

## Adding it to a project

```bash
git submodule add https://github.com/jwill89/shared-tooling.git shared
git -C shared checkout v1.0.0
```

Then include the shared tasks from the project's `Taskfile.yml`, so every repo runs the same commands (`task shared:lint:scripts`, `task shared:repo:check`, and so on) and its own `deploy`, `lint`, `test` and `check` can call them:

```yaml
includes:
  shared: ./shared/repo/Taskfile.yml

tasks:
  deploy:
    desc: Build and deploy to the host (pass flags after --)
    cmds:
      - task: shared:deploy
```

`task deploy` always deploys everything the project has, in order: the backend, then the front end, then a Dalamud plugin, which it publishes only when its version is new. A project whose parts ship separately adds one task per part for deploying it alone, and no `deploy:both` or `deploy:all` (`standards/deploy-and-ops.md`):

```yaml
  deploy:
    desc: Deploy everything - the backend, then the frontend, then the plugin if its version is new
    cmds:
      - pwsh -NoProfile -File scripts/deploy.ps1 -Target main {{.CLI_ARGS}}
      - pwsh -NoProfile -File scripts/deploy.ps1 -Target plugin -IfNewer {{.CLI_ARGS}}
  deploy:backend:   # and deploy:frontend, deploy:plugin, each running one -Target
```

The project's `task check` runs everything CI runs, so a green check means a green CI. That includes every coverage floor CI holds and every generated-file check, with the same numbers its workflow calls pass. Start from this and keep the lines for the stacks the project has:

```yaml
  check:
    desc: Everything CI runs
    cmds:
      - task: lint                # the project's own: ESLint, vue-tsc, golangci-lint, PHPStan, ruff and the rest
      - task: shared:docs:check   # all docs.yml checks: Markdown, repo files and CLAUDE.md, workflow refs, runs-on lines, artifacts' retention, zizmor, gitleaks, CHANGELOG links
      - task: shared:web:specs    # the specs' tsconfig.vitest.json and type-check, as web.yml runs them
        vars: { DIR: web }
      - task: test:coverage       # the project's own: Vitest with its floor, PHPUnit with coverage-check.php
      - task: shared:go:coverage  # each Go module, with its go.yml call's coverage-floor and coverage-exclude
        vars: { DIR: backend, FLOOR: 62.5, EXCLUDE: /internal/db/ }
      - task: shared:python:test  # pytest, held to the floor in pyproject.toml
      - task: generate:check      # the project's own: the committed OpenAPI spec and API types match the code
      - task: shared:web:audit    # npm audit of what the front end ships, as web.yml runs it
        vars: { DIR: web }
      - task: shared:vuln
```

A Go-only bot keeps `lint`, `shared:docs:check`, its `shared:go:coverage` lines and `shared:vuln`; a PHP site keeps `lint`, `shared:docs:check`, `test:coverage` and `shared:vuln`. A repo with a second CHANGELOG passes it, as its `docs.yml` call does: `vars: { CHANGELOGS: CHANGELOG.md plugin/CHANGELOG.md }`.

It is a fragment to copy, with one shared task inside it, rather than a single `shared:check`, because only part of it is the same in every repo. That part is `shared:docs:check`, which runs what `docs.yml` runs, so a check `docs.yml` gains arrives with the release, with no edit to any Taskfile. The rest, each floor, front-end folder and generated file, is the project's own and already written in its workflow calls; a shared task would have to be handed all of them anyway, one step further from the numbers they must equal.

And per stack (each folder's README has the detail):

- **Front end:** add `install-links=true`, `strict-allow-scripts=true` and `min-release-age=3` to its tracked `.npmrc`, approve or deny each dependency's install script with `npm install-scripts` ([standards/packages.md](standards/packages.md#adding-a-dependency)), `npm install -D ../shared/lint/web`, and point `eslint.config.ts`, `prettier.config.js`, `stylelint.config.js` and `tsconfig.app.json` at the package. An app with Vitest specs adds a `tsconfig.vitest.json` that extends its `tsconfig.app.json` (or its lone `tsconfig.json`) and then `@jwill89/lint-web/tsconfig.vitest.json`, which `web.yml` checks; `task shared:web:specs -- --fix` writes it.
- **Static site:** add `install-links=true`, `strict-allow-scripts=true` and `min-release-age=3` to its tracked `.npmrc`, `npm install -D ../shared/lint/web eslint prettier`, point `eslint.config.js` at `@jwill89/lint-web/js` and `prettier.config.js` at `@jwill89/lint-web/prettier`. A site whose `jsconfig.json` sets `checkJs` may add typescript-eslint's type-checked rules from the package's `tseslint` export ([lint/web/README.md](lint/web/README.md#use-it-in-a-project)).
- **Go:** `go run -C shared/lint/go . -dir <module>` writes `.golangci.yml`; the module's own rules go in `.golangci.local.yml`.
- **PHP:** `includes: [../shared/lint/php/phpstan.neon]` in `phpstan.neon`; `...require` the php-cs-fixer rules; `->withSets([.../rector-set.php])` in `rector.php`; and `taint-source` on the `php.yml` call, with the same folders in a `task shared:php:taint` (`vars: { DIR: backend, SOURCE: app routes public/index.php }`) in `task check`. The code needs no Psalm config of its own. A framework that isn't one of the project's packages is found by its own autoloader (`taint-autoload`, `AUTOLOAD`), and one Psalm doesn't know, which is any but Laravel, Symfony and PSR-7's requests, by a stub that marks what hands a request over (`taint-stub`, `STUB`): plant a `$_GET` in a page, watch the check fail, and take it out, since a check that can't see the requests passes too.
- **Python:** `[tool.ruff] extend = "shared/lint/python/ruff.toml"` in `pyproject.toml`, with the project's own rules after it ([code-style.md](standards/code-style.md#python)); `[tool.mypy]` naming the packages, tests included; `[tool.coverage.run] source` and `[tool.coverage.report] fail_under`. The exact Python goes in `.python-version`, and `requirements.txt` and `requirements-dev.txt` are compiled from `.in` files with `uv pip compile --universal --python-version <minor> --generate-hashes` (`standards/packages.md`). `task shared:python:setup` makes `.venv`, and the project's `lint`, `test` and `check` call `shared:python:lint` and `shared:python:test`; CI calls `python.yml`, and `dependabot.yml` takes the `uv` block. Python scripts in a project that isn't a Python project take only the Dependabot block (`uv`, or `pip` for a plain pinned file) and OSV's scan of their requirements: no ruff, mypy or pytest (`standards/packages.md`).
- **API:** `task shared:api:public -- -Update` writes `openapi.public.txt` at the repo's root: read it through before the first commit, since from then on `docs.yml` only fails on what changes. For the attack, a `playwright.api.config.ts` beside `playwright.config.ts` spreads it with `testMatch: '*.attack.ts'`, no retries and a server and database of its own; `e2e/api.attack.ts` calls `attackApi` with the document, the address and each user's headers, `emptyIsLeftOut: true` for a Go API on Huma, and `knownValues` for an id nobody could make up; a `test:api` script runs it; and `api-script: test:api` on the `e2e.yml` call runs it in CI. Locally it needs uv.
- **C#:** `<Import Project="$(MSBuildThisFileDirectory)..\shared\lint\dotnet\analyzers.props" />` in the plugins' `Directory.Build.props`.
- **PowerShell:** `task shared:lint:scripts`, which runs PSScriptAnalyzer with `shared/lint/pwsh/PSScriptAnalyzerSettings.psd1` over every tracked script, and `task shared:test:pwsh FLOOR=<floor>` for the Pester suites in `tests/`, with the floor its `pwsh.yml` call's `coverage-floor` holds; deploy scripts `Import-Module` `shared/deploy/pwsh/SharedDeploy.psd1`.
- **Markdown:** `.markdownlint-cli2.jsonc` with `"config": { "extends": "shared/lint/markdown/markdownlint.jsonc" }` and `shared/**` in its ignores, plus `<dir>/test-results/**` where an end-to-end suite runs, since a failed run leaves Playwright's notes there as Markdown.
- **Repo files:** put the project marker at the end of `.editorconfig` and `.gitattributes`, move the project's own lines below it, then `pwsh shared/repo/Sync-RepoFiles.ps1`.
- **CI:** call the workflows by name, pinned to the exact release the submodule holds, plus the project's own jobs. `changes` comes first and names the repo's areas, each job runs when its area changed, and `report` comes last:

  ```yaml
  jobs:
    changes:
      uses: jwill89/shared-tooling/.github/workflows/changes.yml@v1.0.0
      permissions: { contents: read, actions: read }
      with:
        areas: |
          web: web/** !web/**/*.md
          go: '**/*.go' go.mod go.sum web/index.html
    web:
      needs: changes
      if: fromJSON(needs.changes.outputs.areas).web
      uses: jwill89/shared-tooling/.github/workflows/web.yml@v1.0.0
      with:
        dir: web
        scripts: lint+typecheck+format:check test:coverage build
        fontawesome: true
      secrets:
        FONTAWESOME_TOKEN: ${{ secrets.FONTAWESOME_NPM_TOKEN }}
    go:
      needs: changes
      if: fromJSON(needs.changes.outputs.areas).go
      uses: jwill89/shared-tooling/.github/workflows/go.yml@v1.0.0
      with:
        embed-stand-in: web/index.html
    scripts:
      needs: changes
      if: fromJSON(needs.changes.outputs.areas).scripts
      uses: jwill89/shared-tooling/.github/workflows/pwsh.yml@v1.0.0
    docs:
      uses: jwill89/shared-tooling/.github/workflows/docs.yml@v1.0.0
    osv:
      needs: changes
      if: fromJSON(needs.changes.outputs.areas).lockfiles
      uses: jwill89/shared-tooling/.github/workflows/osv.yml@v1.0.0
    report:
      needs: [changes, web, go, scripts, docs, osv]
      if: failure()
      uses: jwill89/shared-tooling/.github/workflows/report.yml@v1.0.0
      permissions: { contents: read, actions: read }
  ```

  - **Areas:** an area is a name and the globs of its files (`**` any folders, `*` within one name, `!` to take files out). A push is compared with the newest commit of the branch whose CI passed, so what a failed or canceled run changed is checked by the next; a pull request with its base. Every job runs when CI's own files, `shared`, the Taskfile or the editor settings change, when a changed file matches no area and isn't one `ignore` passes over (Markdown, the license), and on any other event. `scripts` (PowerShell files) and `lockfiles` come with every repo; `docs` always runs. A job whose `if:` asks for an area the list doesn't have fails the `changes` job, rather than never running. `task shared:ci:changes` prints which jobs a push of the working tree would run.
  - **At once:** `web.yml` runs the `scripts` in order, and those joined by `+` at the same time, each one's output printed whole as it ends; when one fails the rest of its set still finish, and nothing after the set runs. Join only checks that read the source, not one that writes a file another reads.
  - **A Go server that embeds the front end** needn't wait for the web job, as above: `embed-stand-in` puts one file where the build would go, which is enough to lint, test and compile the server. Each side is then an area of its own, with that file in the Go one, and an end-to-end suite, which builds the front end and runs the server with it, needs both. A Go test that reads what the build makes keeps `needs: [changes, web]` and `download-artifact: web-dist`, with both sides in one area.
  - **A Go package the race detector makes slow** for nothing, since its tests do one thing at a time, goes in `go.yml`'s `race-except`, with the tests that do several things at once, which stay under the detector ([testing.md](standards/testing.md#go)):

    ```yaml
    race-except: |
      # Each test migrates an empty database; this one alone has two connections at once.
      ./internal/db TestTwoWriters
    ```

  - **A job after a job that may be skipped**, such as a release job or an end-to-end suite after the apps it tests, says how it runs, since a skipped need skips it otherwise: `if: ${{ !failure() && !cancelled() && github.event_name == 'push' }}`, or `!failure() && !cancelled() && (fromJSON(needs.changes.outputs.areas).web || fromJSON(needs.changes.outputs.areas).api)`.
  - **The report:** every shared workflow runs its checks through `ci/Invoke-CiCheck.ps1`, which marks the lines a failing check names and writes the failure to the job's summary. `report.yml` merges a run's failures into one report at the head of the run's page and in its `ci-report` artifact: each failed job, the step it stopped at, each failed check with the files and lines it names, the values of the variables its command used that the shared workflows set, and its last lines of output, with each failed check's whole log beside it; a URL's user and password show as `***`, since anyone who can read a public repo can download the artifact. `task shared:ci:report` prints the branch's latest report, the first thing to read when CI fails. A project's own job runs its checks the same way: `env: { CI_TOOLS: ${{ github.workspace }}/shared/ci }`, each check as `& "$env:CI_TOOLS/Invoke-CiCheck.ps1" -Name '<name>' -Command '<command>'` in a `pwsh` step, adding `-Variable NAME` for each variable of its own whose value the report may hold, and the two report steps the shared workflows end with.

- **Self-hosted runners:** every shared workflow runs its jobs on the runners the repo's `CI_RUNNER` variable names, and on GitHub's `ubuntu-24.04` while it is unset, for a scheduled run, for a pull request from another repo, and for a Dependabot branch's pushes and pull requests. With a machine's runners set up ([runner/README.md](runner/README.md)) and started with `task shared:runner:start`, `gh variable set CI_RUNNER --body wsl` moves the repo's jobs there, and its own jobs take the same line, `runs-on: ${{ (github.event_name == 'schedule' || github.event.pull_request && github.event.pull_request.head.repo.full_name != github.repository || startsWith(github.head_ref || github.ref_name, 'dependabot/')) && 'ubuntu-24.04' || vars.CI_RUNNER || 'ubuntu-24.04' }}`; `gh variable delete CI_RUNNER` sends them back. `docs.yml` fails a job that reads `CI_RUNNER` on any other line, but for the ones a Windows job and a job that needs Docker take (runner/README.md, Windows jobs, and Docker for a job), and `task shared:runs-on:sync` rewrites the older ones. Only the jobs move: an artifact they upload is stored on GitHub all the same (runner/README.md, When a job differs from GitHub's). A public repo first requires approval for outside contributors' workflow runs, since a fork's pull request runs its own copy of the workflows (runner/README.md, Setting it up).
- **Workflows and secrets:** `docs.yml` runs zizmor over the repo's own workflows and actions with `lint/actions/zizmor.yml` (`task shared:workflows:audit`), and gitleaks over every commit in its history (`task shared:secrets`), so its checkout fetches the whole history. A gitleaks finding that is no secret, such as a made-up token a test uses, goes in `.gitleaksignore` at the repo's root by the fingerprint gitleaks prints, under a comment saying why; a value still in the tree can carry a `gitleaks:allow` comment on its line instead. `task shared:repo:sync`, which `task shared:update` runs, installs a pre-commit hook in the clone that runs gitleaks over what each commit adds (`task shared:secrets:staged`), so a fresh clone runs it once; `shared:repo:check` fails while the clone has none, and CI leaves the hook alone. Locally zizmor runs through `uvx`, so uv must be installed, and gitleaks is built with `go install` the first time a version runs, so Go must be.
- **CHANGELOG:** `task shared:changelog:links` writes the compare link under each version heading, in the change that adds the version's section; `docs.yml` fails on a heading without one. A repo with a second part versioned apart passes `docs.yml` both files (`changelogs: CHANGELOG.md plugin/CHANGELOG.md`) and writes the second's links with `-- -Path plugin/CHANGELOG.md -TagPrefix plugin-v` (`standards/docs-and-agents.md`).
- **Vulnerabilities:** copy `repo/osv-scanner.example.toml` beside each npm lockfile as `osv-scanner.toml`, take the `package.json` overrides it gives for the packages that lockfile has, and add `task shared:vuln` to the project's `task check`, with `task shared:web:audit` (`vars: { DIR: web }`) for each front end `web.yml` audits. OSV-Scanner and the npm audit both pass over what that file names. The scan looks up the release of Go a `go.mod` requires as well as its modules, so a Go security release shows as an advisory against that `go.mod`; it needs no `osv-scanner.toml` for that. A new advisory against a lockfile nobody changes shows only at the next push that runs `osv`, so a weekly scan runs it between pushes, from a workflow file of its own (`.github/workflows/scan.yml`), since a schedule on the CI workflow would run every job:

  ```yaml
  name: Weekly scan
  on:
    schedule:
      - cron: '23 6 * * 1'   # Mondays, 06:23 UTC
    workflow_dispatch:
  permissions:
    contents: read
  jobs:
    osv:
      uses: jwill89/shared-tooling/.github/workflows/osv.yml@v1.0.0
    fuzz:   # for a Go module with fuzz tests
      uses: jwill89/shared-tooling/.github/workflows/fuzz.yml@v1.0.0
      with:
        dir: backend
  ```

  GitHub mails a failed scheduled run to whoever last changed its `cron` line, and turns a public repo's schedule off after 60 days without activity in the repo. A scheduled run goes to GitHub's runners even where `CI_RUNNER` is set, since the self-hosted ones run only while started, so on a private repo each scan uses the account's Actions minutes.
- **Pushing:** add `push: { interactive: true, cmds: [task: shared:push] }`, so `task push` takes the in-range updates Dependabot would open (`task shared:deps` lists them, `task shared:deps:update` takes them), starts the self-hosted runners when the repo's CI uses them, pushes, and follows the CI run to its verdict; CI does the checking. Majors are only listed, for Dependabot to open one by one.

A fresh clone needs `git submodule update --init` once (or `git clone --recurse-submodules`). The repo is public, so CI fetches it with the default token.

## Versions

The whole repo carries one version, in `VERSION`, and every release is an exact tag (`v1.2.0`). A project points both of its uses of shared-tooling at the same tag: the submodule (the configs and scripts in `shared/`) and every `uses: jwill89/shared-tooling/...@v1.2.0` in its workflows (what GitHub runs). If the two named different releases, CI would run one release's workflow against another's scripts, so the shared `docs.yml` workflow fails when they differ. There is no moving `v1` tag: each project takes a release on purpose, when it's ready.

What the numbers mean (CHANGELOG.md says it too):

- **Major:** a project has to change its own files to take it.
- **Minor:** new rules, tasks or features; a new lint rule can raise findings when a project takes it.
- **Patch:** fixes that change nothing a project relies on.

### Making a release

Note the change under `## [Unreleased]` in CHANGELOG.md as you make it. Then, on a clean `main`:

```bash
task release -- 1.2.0
git push origin main v1.2.0
```

The release task sets the version in `VERSION`, in `lint/web`'s and `test/a11y`'s `package.json` and lockfile (so a project's npm always takes the new copy) and in the deploy module's manifest, turns Unreleased into the release's section, writes its compare link, commits, and tags. It pushes nothing.

### Taking a release in a project

```bash
task shared:update -- v1.2.0
```

It checks out the tag in `shared/`, then hands over to that release's own copy of the script, which:

- points every shared workflow ref at the tag;
- rewrites an older `runs-on` line of the project's own jobs, and names one it can't (`task shared:runs-on:sync` does the same on its own);
- re-syncs `.editorconfig` and `.gitattributes`, if the project has adopted them, writes `CLAUDE.md` where it is missing, and names one that isn't in the standard form;
- rewrites each `.golangci.yml` the template made;
- wherever `@jwill89/lint-web` or `@jwill89/test-a11y` is used, first raises the project's own copy of any of their peers (ESLint, Prettier, Stylelint and TypeScript for `lint/web`, Playwright for `test/a11y`) that falls outside the range the release declares, with `npm install -D <tool>@<range>`;
- then re-installs the packages;
- in each front end with Vitest specs, writes `tsconfig.vitest.json` where it is missing, or adds the shared base to an `extends` that lacks it, and names what it leaves for you, as `web.yml` would fail on it.

A release that raises a peer's range, as v2.0.0 raises Stylelint to 18, would otherwise leave the project uninstallable: npm refuses the new package beside the old tool. Raised first, the tool only overrides the old package's peer, with an `ERESOLVE overriding peer dependency` warning, until the next install replaces that package. Only a tool the project lists in its own `devDependencies` is raised, and only when the version its lockfile holds is outside the range; one pinned to an exact version stays pinned (`--save-exact`), and the script names each one it raises. A project's own plugin that still needs the old tool (a Stylelint plugin with no release for the new major) fails that first install until the project drops or replaces it.

Review the diff and commit it as one change. `-- v1.2.0 -SkipInstall` leaves npm, the peers included, and the Go configs alone. `task shared:version:check` runs the same check CI does.

A release for one stack moves the submodule for every project that takes it, but a project that doesn't use that folder sees nothing different.

## This repo's own checks

`AGENTS.md` is the guide to changing this repo: its conventions, the traps, and the steps for a new rule, workflow, deploy function or lint config, and for a release.

`.github/workflows/ci.yml` runs the same tools on this repo, and `task check` runs them all locally: PSScriptAnalyzer on its scripts, what `docs.yml` checks (markdownlint on its docs, the repo files and `CLAUDE.md`, the workflow refs with `-Shared .`, since this repo is its own shared folder, zizmor on its workflows and actions, gitleaks on its history, and the CHANGELOG's compare links), the sync tool linted by its own template and checked by govulncheck, the shared ruff config loading on `test/python`'s script (ruff and mypy at pinned versions through `uvx`, so uv must be installed), actionlint on the workflows, every `lint/web` config and `test/*` preset loading from its own install (`task presets`), every suite through `task test` (the Go modules' tests, the presets, the npm update script's test, and the Pester suites in `tests/`, held to their coverage floor, with the deploy module's remote shell replayed as root in WSL Ubuntu, which `ci.yml` replays on GitHub's `ubuntu-24.04`), and OSV-Scanner over its lockfiles. `task setup` installs what those loads need, and `task push` takes the in-range dependency updates, pushes and follows CI, as it does in a project.

## License

MIT; see `LICENSE`. It covers this repo only: each project that holds it as a submodule keeps its own license.
