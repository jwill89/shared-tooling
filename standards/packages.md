# Packages

Which packages each stack uses and avoids, and how dependencies are added, pinned, updated and audited.

## How a choice is enforced

- Each table row is a rule: use what the Use column names, and add nothing the Don't use column names. [review]
- A banned import belongs in the shared lint config, so the build fails on it: golangci-lint's `depguard` in `lint/go` for Go, ESLint's `no-restricted-imports` in `lint/web` for the front end. A row stays [review] until its ban is there. [review]
- A new ban is a shared-tooling change, and reaches each project by a release. [review]

## Go

| Use | Don't use | Why | Checked |
| --- | --- | --- | --- |
| `modernc.org/sqlite` | `github.com/ncruces/go-sqlite3` | Pure Go, so CI's race build tests the driver production runs | [review] |
| huma v2: typed handlers, RFC 9457 errors, OpenAPI generated from code | kin-openapi; a hand-written spec | One source for the API and its spec | [review] |
| The standard library first (`net/http`'s ServeMux, `http.CrossOriginProtection`), then `golang.org/x/oauth2` and `golang.org/x/time/rate` | A dependency that adds more code than it replaces | Small pieces, such as an image cropper or Web Push, are written in-house | [review] |
| sqlc for queries; goose v3 with embedded SQL, run at startup | GORM, ent or any ORM | sqlc compiles every query against the schema | [review] |
| `github.com/coder/websocket` | `golang.org/x/net/websocket` | | [review] |
| alexedwards/scs with its SQLite store, for sessions | | | [review] |
| goldmark for Markdown, its HTML sanitized by bluemonday | | | [review] |

- Raise each direct Go requirement by name, never with `go get -u ./...`, because `modernc.org/sqlite` is released against one exact `modernc.org/libc`. [review]

## Front end

| Use | Don't use | Why | Checked |
| --- | --- | --- | --- |
| ESLint | oxlint | oxlint can't lint Vue `<template>` blocks, where the accessibility rules run | [review] |
| The shared `lint/web` package (ESLint, Prettier, Stylelint, the base tsconfig), installed from the submodule | Per-project lint configs; the old eslint-config submodule | One shared set, with only the project's own rules after it | [review] |
| `eslint-plugin-jsx-a11y-x` for a React app, through `lint/web`'s React config | `eslint-plugin-jsx-a11y` | The original supports ESLint only up to 9 | [review] |
| TypeScript `~6.0`, inside `lint/web`'s peer range | TypeScript 7, for now | typescript-eslint supports TypeScript below 6.1, and vue-tsc can't run on 7 yet, though its peer range doesn't say so; the hold ends when both support 7.1 | [review] |
| knip, listing only the entry points it can't infer | | It fails on unused files, exports and dependencies | [review] |
| Vitest on jsdom, with `@vue/test-utils` and `@vitest/coverage-v8` | happy-dom | jsdom behaves more like a real browser | [review] |
| Playwright, with axe through the shared `test/a11y` package | Puppeteer, Cypress | | [review] |
| Reka UI for headless primitives (see [components.md](components.md)) | Bulma, once the component kit replaces it | | [review] |
| Tiptap 3 with its Markdown package, as the one editor, storing Markdown | Another rich-text editor | Every `@tiptap/*` package stays on one version | [review] |
| Font Awesome through `@fortawesome/fontawesome-svg-core` and the `<font-awesome-icon>` component (see [components.md](components.md#icons)): the free packages (`@fortawesome/free-*-svg-icons`) where they cover a site's icons, otherwise the Pro kit package (`@awesome.me/kit-…`) the owner assigns it, which several sites may share | The per-style Pro packages (`@fortawesome/pro-solid-svg-icons` and the like); a kit script or any icon CDN; icon CSS classes | Only the icons a project imports ship, and nothing is fetched or metered per page view; the free packages need no registry token | [review] |
| Every library bundled through npm; fonts self-hosted as WOFF2, with their licenses checked | CDN scripts; Google Fonts | No outside dependency that can go down | [review] |
| openapi-typescript, run through `npx` at a pinned version, and openapi-fetch | TanStack Query | A small `useApi` composable covers loading state | [review] |
| Plain form components over one submit wrapper | A form library; Nuxt or any SSR | | [review] |
| PrimeVue 4, where an app still uses it | PrimeVue 5 | It moved to a license-key model, and the component kit replaces PrimeVue | [review] |

## PHP

| Use | Don't use | Why | Checked |
| --- | --- | --- | --- |
| `config.platform.php` set to the exact PHP production runs, raised only after the server is upgraded | | Composer then resolves for what production runs | [review] |
| Caret ranges floored at the installed versions | `"*"` constraints | | [CI] |
| composer-unused and composer-require-checker (`composer deps:check`), with every directly used package and `ext-*` declared and checked against production's `php -m` | Relying on a transitive package | | [CI] |
| ergebnis/composer-normalize, run in CI with `--dry-run` | | | [CI] |
| roave/security-advisories, with `composer audit` gating CI | | | [CI] |
| `require-dev` for anything only dev tooling uses, its symbols whitelisted by name for composer-require-checker | Loading dev tooling in production | | [CI] |

## Python

| Use | Don't use | Why | Checked |
| --- | --- | --- | --- |
| uv, at a pinned version, for Python itself, environments and installs | pip, venv, virtualenv, pyenv | One tool installs the exact Python `.python-version` names, on the dev machine, in CI and on the host | [CI] |
| Requirements files compiled from `.in` files with every package pinned and hashed, installed with `uv pip install --require-hashes -r` | Poetry, Pipenv, `uv.lock`, a requirements file written by hand | Every machine installs the same packages, checked, and Dependabot's uv ecosystem updates the files (below) | [CI] |
| ruff, for lint and format, on the shared `lint/python` config | black, isort, flake8, pylint | One tool and one config for both | [lint: ruff] |
| mypy, always `--strict` | | | [lint: mypy] |
| pytest with pytest-cov | unittest's runner | The floor lives in `pyproject.toml` ([testing.md](testing.md#python-pytest)) | [CI] |
| pydantic models for an API's bodies, its OpenAPI spec generated from them | A hand-written spec | One source for the API and its spec | [review] |
| gunicorn behind Apache, for a web service | The framework's development server, in production | | [review] |
| `sqlite3` from the standard library | | | [review] |

- An `.in` file names the packages the code imports directly, each with a range floored at the pinned version and capped below its next major (`flask>=3.1.3,<4`; below its next minor for a 0.x package), and `task shared:deps:update` raises a floor with its pin. `requirements.in` holds what the server runs, and `requirements-dev.in` holds `-r requirements.in`, `-c requirements.txt` and the tools, so development runs the server's exact versions. [review]
- The files are compiled with `uv pip compile --universal --python-version <major.minor> --generate-hashes <file>.in -o <file>.txt`, so they hold every platform's packages (a Windows-only one under its marker) and resolve for the Python production runs. Never with `--custom-compile-command`: the header keeps that real command, which Dependabot and `task shared:deps:update` run again. [review]
- A package pinned by URL, such as a model wheel, is compiled with its hash too. No release list or advisory database knows it, so it moves by hand, with the package whose version it must match held in `dependabot.yml`. [review]
- Python scripts in a project that isn't a Python project, such as a data script beside a Go service, keep their packages in a pinned requirements file in the scripts' folder. Dependabot updates it, under `uv` for a file compiled with hashes as above or `pip` for a plain pinned one, its block's `directory` naming that folder, and OSV-Scanner scans it (`osv.yml` and `task shared:vuln` take every tracked `requirements*.txt`). They take none of a Python project's tools: no ruff, no mypy, no pytest and no floor ([testing.md](testing.md#python-pytest)). [review]

## C\#

| Use | Don't use | Why | Checked |
| --- | --- | --- | --- |
| The `Dalamud.NET.Sdk` MSBuild SDK, on the .NET 10 SDK | NuGet Dalamud packages | The SDK supplies the target framework and Dalamud's references | [CI] |
| xUnit v3 for plugin tests | | | [review] |

## Every stack

| Use | Don't use | Why | Checked |
| --- | --- | --- | --- |
| SQLite, and a database-backed queue (Laravel's `database` driver) | Redis or a message broker | Nothing more always-on on a server whose memory is tight | [review] |

## Adding a dependency

- Check the license of every new dependency, transitive ones included, and of every font and data source. [review]
- A data source is adopted only after its terms allow keeping what it gives: no paid API, no scraping. [review]
- Install with `npm ci`, and use `npm install <pkg>` only to add a package. [CI]
- Shared packages install from the submodule as copies, `file:../shared/...` with `install-links=true` in a tracked `.npmrc`, since through a symlink ESLint can't find its plugins. [CI]
- A dependency's install script runs only where the front end's `package.json` approves it in `allowScripts`, pinned to the version reviewed (`npm install-scripts approve <pkg>`), since an install script is how a hijacked package reaches a developer's machine. One the app doesn't need, such as install analytics, or a build from source that a prebuilt binary makes needless, is denied (`npm install-scripts deny <pkg>`). The tracked `.npmrc` sets `strict-allow-scripts=true`, so a script neither approved nor denied fails the install, and CI's install fails on one too. [CI]
- npm takes a release only once it has been out three days, by when a hijacked one has usually been pulled: the tracked `.npmrc` sets `min-release-age=3`, with `min-release-age-exclude[]=@awesome.me/*` where the project installs its own Font Awesome kit. Dependabot already waits three days before a version update, and not before a security update. A security fix that can't wait is installed with `--min-release-age=0`. [CI]
- The Font Awesome Pro registry token lives in each developer's own `~/.npmrc` and in the repo's `FONTAWESOME_NPM_TOKEN` Actions and Dependabot secrets, never in a tracked file (see [security.md](security.md)). [review]
- A Font Awesome kit holds only the styles its sites import from. Every style adds about 10 MB to each download of the kit, CI's included, and those downloads count against the account's monthly bandwidth: a kit of every style is a download of about 200 MB, and one of four styles about 40 MB. A style goes into the kit when a site first imports from it, and comes out when the last import goes. [review]
- Font Awesome Pro files (a kit's icons, a downloaded package) are never committed, so a public repo may install a kit; a repo that has to hold them stays private. [review]

## Versions and holds

- Tool versions are pinned exactly, and the shared workflows' inputs hold the pins: golangci-lint, govulncheck, markdownlint-cli2, PSScriptAnalyzer and uv. A Python project's own tools (ruff, mypy, pytest) are pinned in its dev requirements. [CI]
- golangci-lint is built with the project's own Go toolchain. [CI]
- A generator run through `npx` names a fixed version. [review]
- A runtime's version lives in one file that CI reads: Node's in `.nvmrc`, with `engines.node` matching, and Go's in the `go` line of `go.mod`, which names the release the module requires and is raised when a Go security release lands; a `toolchain` line equal to it is left out, since `go mod tidy` drops it. [review]
- Python's version lives in `.python-version` as an exact patch (`3.14.9`), which `python.yml`, `e2e.yml`, `task shared:python:setup` and the deploy read. It is raised when a Python security release lands, as Go's is; Dependabot doesn't update it. `requires-python` in `pyproject.toml` and the compile's `--python-version` name its minor. [CI]
- A version held on purpose is held in config (a `~` pin, a Dependabot ignore or a Composer `conflict`), and AGENTS.md records why it is held and what ends the hold. [review]
- A hold stays until its reason is gone. [review]
- A major of a tool `lint/web` owns (ESLint and its plugins, Prettier, Stylelint and its configs) moves in shared-tooling first and reaches a project with `task shared:update`. [review]
- A project keeps its own `eslint`, `prettier`, `stylelint` and `typescript` ranges inside `lint/web`'s peer ranges. [CI]

## Updates

- Dependabot runs weekly on Monday for every ecosystem in the repo, from a `dependabot.yml` copied from `repo/dependabot.example.yml`. [review]
- Python's compiled requirements are updated under Dependabot's `uv` ecosystem, not `pip`. Read from Dependabot's source (dependabot-core, November 2026): its uv ecosystem compiles a requirements file again with `uv pip compile`, taking `--universal`, `--python-version` and `--generate-hashes` from the command in the file's header, while its pip ecosystem compiles it with pip-tools' `pip-compile`, which keeps neither `--universal` nor `--python-version`, so a Windows-only package would leave the file. [review]
- A push goes through `task push`, so Dependabot finds little left to open: it takes the in-range updates Dependabot would open (`task shared:deps`, which leaves out what `dependabot.yml` holds) after asking and commits them as one `chore(deps)` commit, holds Dependabot's alerts to the `osv-scanner.toml` files, starts the self-hosted runners when the repo's CI uses them, pushes, and follows the CI run to its verdict. CI runs the checks and the advisory scan, once; `task check` is for checking before a commit. Majors are only listed: Dependabot opens each alone, to be read first. [review]
- Every project's `task check` includes `task shared:vuln`, and `task shared:web:audit` for each front end `web.yml` audits, so a known advisory fails locally before CI's OSV or web job finds it. [review]
- Minors and patches are grouped per ecosystem, and majors come one by one. [review]
- Dependabot ignores held majors and the majors of tools `lint/web` owns, and leaves out the `shared/` submodule and the shared workflows' refs (`jwill89/shared-tooling*` under `github-actions`), since a shared-tooling release is taken on purpose, submodule and refs together, with `task shared:update`. [review]
- A major is planned apart from in-range updates: check its breaking changes against the code and specs before taking it, and recheck the library's APIs after. [review]
- `npm audit fix` runs without `--force` and lands as its own commit. [review]
- A NuGet vulnerability advisory stays a warning under warnings-as-errors, so a new advisory can't block a release; Dependabot raises the update. [CI]

## Audits

- CI audits dependencies and gates the build: `npm audit --omit=dev` in `web.yml`, failing at high (`repo/Invoke-NpmAudit.ps1`, which `task shared:web:audit` runs too), `composer audit` in `php.yml`, govulncheck in `go.yml`, and OSV-Scanner over every lockfile in `osv.yml`. [CI]
- Python's audit is OSV-Scanner over the compiled requirements files (`requirements.txt` and `requirements-dev.txt` alike), in `osv.yml` and `task shared:vuln`; pip-audit isn't used, since the pinned files list every package already. [CI]
- Go keeps govulncheck beside OSV-Scanner, since govulncheck checks whether the vulnerable code is actually called. A Go module OSV-Scanner flags is still raised to its fixed version once a tagged release carries the fix, even when govulncheck finds the code unreached. [CI]
- An advisory OSV-Scanner reports is fixed by raising the package. Only one that reaches nothing that ships (lint, test or build tooling), and whose fix no dependent's range takes, may be passed over: in an `osv-scanner.toml` beside the lockfile, copied from `repo/osv-scanner.example.toml`, each entry with its reason and an `effectiveUntil` three months out, when it is looked at again. The npm audit (`web.yml`, `task shared:web:audit`) honors the same file, passing over each advisory it names, and every package npm flags only through one, until its `effectiveUntil`, so the file stays the one record of the decision. It matches an entry by the advisory's GHSA id, the id npm reports, so an npm advisory's entry names that id rather than a CVE. [CI]
- Dependabot's alert for an advisory an `osv-scanner.toml` passes over is dismissed as a tolerable risk with the entry's reason, and opened again once the entry goes or runs out, so the file is the one record of the decision and Dependabot's security update job doesn't fail on it every run. `task shared:deps:alerts` does it, and `task push` runs it. [review]
