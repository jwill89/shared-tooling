# Changelog

The changes a project would notice in shared-tooling, by release. A project takes a release with `task shared:update -- v<version>`; see README.md. The format is [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow [Semantic Versioning](https://semver.org/):

- **Major:** a project has to change its own files to take it (a renamed export, a removed input, a moved file).
- **Minor:** new rules, tasks or features. A new lint rule can raise findings in a project when it takes the release.
- **Patch:** fixes that change nothing a project relies on.

## [Unreleased]

## [4.13.1] - 2026-12-26

### Fixed

- CI's `changes` job no longer fails when none of the branch's passing commits is an ancestor of the one pushed, as after Dependabot rebases its pull request. It said every job runs, then ended with the exit code git had answered "not an ancestor" with, so none did.

## [4.13.0] - 2026-12-24

### Added

- `ci/Get-Dalamud.ps1` fetches the Dalamud files a plugin compiles against, held to one Dalamud release by its checksum. A project whose own workflow fetches `latest.zip` can call it instead.
- `task runner:token` gives the self-hosted runners a GitHub token of their own, limited to the repos they serve, in place of `gh`'s, which can do everything you can. [A token of their own](runner/README.md#a-token-of-their-own) has the steps. `task shared:runner:status` says which one they use and when it ends.
- The standards ask the host for a vhost that refuses every name that isn't a site's own ([A name that isn't a site's](deploy/pwsh/README.md#a-name-that-isnt-a-sites) has the file).

### Changed

- `dotnet.yml` builds a plugin against the one Dalamud release `ci/Get-Dalamud.ps1` holds to, 15.0.4.3, and checks the archive before it unpacks it, where it took whatever `latest.zip` held that day. A new Dalamud reaches a project's CI with a release of these files; `dalamud-url` with `dalamud-sha256` names another until then. A `dalamud-sha256` alone, which held `latest.zip`, now needs its `dalamud-url`.
- The standards say a name that only repeats the project's own, such as its unit or its log file, may be written out in a public repo.
- The pre-commit hook `task shared:repo:sync` installs, and `task shared:secrets` with it, builds gitleaks once for each release and reuses that build. It went through `go run` before, which checked the build at every commit and, whenever Go moved to a new version, held a commit for half a minute while it built gitleaks again.

## [4.12.1] - 2026-12-24

### Changed

- `php.yml` tests on PHP 8.6 when a project names no `php-version`, where it was 8.5.
- The self-hosted runners' job image no longer holds Python 3.14, which no project uses. A project that names it gets it downloaded in each job.
- The standards ask a systemd unit for an empty `CapabilityBoundingSet=` and a `UMask=`, a PHP-FPM pool to keep errors off the page, and the rule that refuses PHP in a writable folder to cover `.phtml` and `.phar` ([The vhost](deploy/pwsh/README.md#the-vhost) has the new one).
- The standards leave a request's size to the app. Apache's `LimitRequestBody` doesn't hold a request it passes to a service or to PHP-FPM, so a vhost that sets it for one can drop the line.
- [Moving a site to another PHP](deploy/pwsh/README.md#moving-a-site-to-another-php) has the last step, pointing Apache's own handler at the new PHP and turning the old PHP-FPM off.

## [4.12.0] - 2026-12-23

### Added

- `Install-HostConfig` moves a site's PHP-FPM pool from one PHP to another when `-PhpVersion` changes, and a failure, a retry or `Restore-HostConfig` moves it back. It left the old PHP's copy in place, on the same socket: the new PHP-FPM then ended on its reload, with every pool in it, while the site stayed on the old PHP and the deploy could still pass. [Moving a site to another PHP](deploy/pwsh/README.md#moving-a-site-to-another-php) has the rest of the move.

### Changed

- `Install-HostConfig` looks for another pool with the site's user or socket in every PHP's `pool.d`, where it looked only in its own PHP's, and refuses a site whose pool is in two of them, naming both. It takes a pool as listening only when `-PhpVersion`'s PHP-FPM is the one that listens, and after a reload for a second on end. The check could pass on the process the reload was about to replace.
- `attackApi` (`test/e2e/api.js`) first sends every operation the whole list of requests made for it, each breaking one of the document's rules, however long that takes, and only then requests at random for `seconds`, now 30 unless given rather than 45. The list had a third of the run's time, split evenly over the operations, and what didn't fit was dropped: of an API with 119 operations, 45 seconds sent less than half of it. A project can see findings it didn't before, and the attack takes up to a minute longer. A server that can't be sent the list in `listSeconds` (180 unless given) is a problem, `not-tried`.
- The tools the workflows and tasks run are at their newest: golangci-lint v2.16.0, govulncheck v1.11.0, OSV-Scanner v2.8.1, Psalm 7.49.0, Schemathesis 4.36.5, markdownlint-cli2 0.25.0, uv 0.14.0 and Pester 6.3.0. golangci-lint can raise G602 (an index gosec can't tell is in range) where v2.15.0 didn't.
- Pester 6 runs the suites, and `test/pwsh/Invoke-PesterSuite.ps1` takes no Pester 5. It removes `Assert-MockCalled` (use `Should -Invoke`), `-Focus` and `Set-ItResult -Pending`, and a mock whose filters all miss no longer calls the real command. A machine that runs `task shared:test:pwsh` needs it: `Install-PSResource Pester -Version 6.3.0 -Scope CurrentUser`.
- The scripts and the deploy module need PowerShell 7.6, since Microsoft's support for 7.4 and 7.5 ended on 10 November 2026. A project's own `#Requires -Version 7.4` can stay as it is.
- `@jwill89/lint-web` needs typescript-eslint 8.77, eslint-plugin-vue 10.14 and globals 17.15.1 or newer, which a project's install brings in when it takes the release. Its presets report the same findings as before.
- The self-hosted runners' job image is Ubuntu 26.04 rather than 24.04, and takes PHP from Sury's own repository, since the `ondrej/php` PPA has nothing for 26.04. It holds PHP 8.6 beside 8.5, each with its dev package, without which `setup-php` installed PHP again in every job. A job GitHub's runners take still runs on 24.04.
- The job image holds Node 26.15.1, the .NET 10.0.405 SDK, PowerShell 7.6.11, yq 4.55.1, Python 3.15.3 beside 3.14.9, and the tools above at their new versions. A `uvx` tool with no Python asked for now runs on 3.15. The next start of the runners builds the image.

### Fixed

- On the self-hosted runners, PowerShell sessions that overlapped in a job could corrupt PowerShell's startup file, after which every later start in that job crashed (exit 134, [PowerShell/PowerShell#26528](https://github.com/PowerShell/PowerShell/issues/26528)). The job image now holds that file read-only.
- `attackApi` could send the first operation with a pattern in its document next to none of the requests at random in a short run. Hypothesis builds its tables of characters for the first pattern it meets, which took longer than that operation's share of the time. It is now done before the time starts (`test/e2e/api_hooks.py`). This also failed the web job of shared-tooling's own CI.
- `attackApi` failed when the connection of one request among thousands was cut. It now sends such a request up to twice more, so only one that is cut each time ends the run.
- When one user's run failed, `attackApi` didn't wait for the others, and on Windows said only that its folder was busy (`EBUSY`). It now waits for them all, then gives the reason.

## [4.11.2] - 2026-12-23

### Fixed

- `attackApi` (`test/e2e/api.js`) with `emptyIsLeftOut` sent an optional list in the address as a value per item, even where the document says it is joined by commas. A server that reads the first value alone then answered a list that was too long, and the attack reported it as `negative_data_rejection`.

### Security

- `repo/osv-scanner.example.toml` gives the `package.json` override that clears domutils' six advisories of 22 December 2026 (GHSA-42h4-gpjh-8xhf, GHSA-67qx-9g9r-35qr and four more), which every project with `lint/web` has through postcss-html. Only linting reaches it. A project adds the override itself, since npm reads overrides from the project's own `package.json` alone.

## [4.11.1] - 2026-12-22

### Changed

- `task shared:lint:scripts` (`lint/pwsh/Invoke-ScriptLint.ps1`) also lints a script not yet added to git, whose findings used to show first in CI.

### Fixed

- `docs.yml`'s check of `openapi.public.txt` couldn't find its script, so the docs job of every project on 4.11.0 failed.
- `attackApi` (`test/e2e/api.js`) reports an operation it never sent a request to, as `not-tried`. On a slow machine it could run out of time before it had sent anything, and pass.

## [4.11.0] - 2026-12-22

### Added

- `test/e2e/api.js`: `attackApi`, which attacks a project's API from its OpenAPI document with Schemathesis, run by uv, against a server on this machine: made-up requests to every operation, as a visitor and as each kind of user at once. It returns a line for each server error, operation that answers without its sign-in, object one user reads of another's, answer with a field the document doesn't list, input taken that the document rules out, and answer that shows an error's detail or the server's version, and for a run that was signed out or turned away by a rate limit. A 502, 503 or 504 isn't counted, since the server may be without an outside service it needs. `standards/testing.md` asks for it in every site with an API.
- `e2e.yml`'s `api-script` input names the npm script that runs that attack, after the suite, and its `uv-version` input the uv it uses.
- `task shared:api:public` (`repo/Test-PublicField.ps1`), which `docs.yml` and `task shared:docs:check` run: it fails when the project's OpenAPI document lets a visitor who isn't signed in be sent a field `openapi.public.txt`, at the repo's root, doesn't list. A project with an `openapi.json` and no list fails until `task shared:api:public -- -Update` writes one.
- `task shared:php:taint` (`lint/php/Invoke-TaintAnalysis.ps1`), and `php.yml`'s `taint-source`, `taint-autoload` and `taint-stub` inputs: Psalm's taint analysis, which fails where something a request brings reaches SQL, a file's path, a page's HTML or the like unchecked, and where it meets a class it can't find. It is off until `taint-source` names the code.
- `task shared:go:fuzz` (`test/go/Invoke-GoFuzz.ps1`), which runs each fuzz test of a Go module for a time, and `fuzz.yml`, a workflow that does so from a project's weekly run.
- `standards/testing.md`: what reads bytes or text from outside the app has a fuzz test. `standards/security.md`: the list of public fields, and the taint analysis.

## [4.10.2] - 2026-12-21

### Fixed

- `Install-PythonEnvironment` closes the lock files uv leaves writable by every account in `<app dir>/python`, `cache` and `venvs`, so a deploy that installs Python or builds an environment leaves nothing there that another account can write, and `Test-RemotePermission -RootOwned` passes on those folders.

## [4.10.1] - 2026-12-20

### Fixed

- `Test-RemotePermission -Private` no longer reports a file open to others inside a folder they can't enter, which no other account can reach: an app writing files with a umask of 022 into its closed data folder failed every deploy. The path itself must still be closed, and anything below it that another account could reach.

## [4.10.0] - 2026-12-20

### Added

- `docs.yml` and `task shared:docs:check` audit the repo's own workflows and actions with zizmor (`task shared:workflows:audit`, `lint/actions/zizmor.yml`), at the version `docs.yml`'s new `zizmor-version` input names, run by the uv its `uv-version` input names. It fails on a checkout that leaves its token on disk, an outside action named by a tag, a token with more permissions than its job uses, and the rest of zizmor's audits.
- `docs.yml` and `task shared:docs:check` read every commit in the repo's history with gitleaks (`task shared:secrets`) for a key, token or password, at the version `docs.yml`'s new `gitleaks-version` input names, and `docs.yml` now checks out the whole history for it. A finding that is no secret goes in `.gitleaksignore` by its fingerprint.
- `task shared:repo:sync`, which `task shared:update` runs, installs a pre-commit hook in the clone that runs gitleaks over what each commit adds (`task shared:secrets:staged`), and lets the commit through with a warning where `task` isn't installed. `task shared:repo:check` fails while the clone has no hook, or has one of its own in its place.
- `standards/security.md`: gitleaks reads each commit, and zizmor each workflow and action.
- `test/e2e/security.js`: `watchSecurity`, a passive security check for the end-to-end suites, run from a fixture every spec uses. It holds every page and API answer the specs see to the headers `standards/security.md` asks for, and fails on a header that names the server's software and version, an error's detail or a private network address in a body, and a cookie a script can read or that SameSite doesn't keep to the site. `standards/testing.md` asks every suite to run it.
- `Test-RemotePermission` in the deploy module checks owners and modes on the host at the end of a deploy: what the app runs, hands out or loads as code belongs to root alone, with the folders above it (`-RootOwned`), and its databases, env file, logs and cached settings are closed to other accounts (`-Private`). It lists each problem and fails, changing nothing. `standards/deploy-and-ops.md` has every deploy end with it.

### Changed

- `standards/security.md`: naming an outside action by the full commit of an exact release is checked by zizmor.
- A scheduled run goes to GitHub's runners even where `CI_RUNNER` is set, since the self-hosted runners run only while started, so a weekly scan (`.github/workflows/scan.yml`, README.md) runs on time. The shared workflows' jobs do so now; `task shared:update` rewrites the project's own `runs-on` lines that read `CI_RUNNER`, and the comment above each, and `docs.yml` fails a line in the older form.

### Fixed

- `ci/go-tool.sh` and the self-hosted runners' image name a Go tool whose package ends in a major version, such as `example.com/tool/v8`, for the element before it, as `go install` does, so the image's build of it is found.

## [4.9.0] - 2026-12-20

### Added

- `standards/packages.md`: a front end's tracked `.npmrc` sets `strict-allow-scripts=true`, so npm runs a dependency's install script only where `package.json`'s `allowScripts` approves it and stops on one it neither approves nor denies, and `min-release-age=3`, so npm takes no release under three days old.

### Changed

- `task shared:deps` and `task push` offer no npm release younger than the front end's `min-release-age`, which `npm install` would refuse.

### Security

- `web.yml` and `e2e.yml` run a dependency's install script only where `package.json`'s `allowScripts` approves it, pass over one it denies, and stop on one it names neither way, as npm does on the developer's machine. Their install also stops when the front end's `.npmrc` doesn't set `strict-allow-scripts=true` and a `min-release-age`.

## [4.8.0] - 2026-12-20

### Added

- `standards/security.md`: an action from outside GitHub's own is named by the full commit of an exact release, with the release in a comment after it.
- `ci/go-tool.sh` runs a Go tool at a pinned version: the self-hosted runners' build of it where the image has one, or `go run` as before.
- `docs.yml` and `task shared:runs-on:check` accept a third `runs-on` line that reads `CI_RUNNER`, the one for a job that needs Docker on the self-hosted runners, which sends another repo's pull request and Dependabot's branches to GitHub's `ubuntu-24.04` as the other two do.

### Security

- A job on the self-hosted runners can no longer open a connection to the home network: not the machine itself, the router or modem, or any other device on it. It reaches the internet alone, from the runners' next start, and `task shared:runner:status` says whether that holds.
- On the self-hosted runners, a repo in `DockerRepos` gives the machine's Docker only to a job whose `runs-on` names the repo's Docker scale set, `<Name>-docker`, from the runners' next start. Its other jobs run without Docker, as every other repo's do, and a job that needs Docker but still names the ordinary set fails.
- The shared workflows run uv's and PHP's setup actions from a fixed commit of an exact release, which their owners can't change after the fact.
- On the self-hosted runners, each repo's Linux jobs keep their download and build caches on a volume of their own, from the runners' next start, so no job reads what another repo's job left there, and the cache the repos shared goes. npm's downloads stay shared, read only by the lockfile install, which checks each package against the lockfile, so a Font Awesome kit several sites install is still downloaded once. `CacheSize` caps the volumes together, emptying the largest first.
- The self-hosted runners' image holds a build of golangci-lint, govulncheck, OSV-Scanner and actionlint at the versions the workflows pin, made from source that Go checks against its checksum database, and `go.yml` and `osv.yml` run it there rather than building their own. No repo's cache holds those tools, and a job saves their build.

### Fixed

- `task shared:deps` and `task push` say when Composer can't take any update, and why. One advisory against the PHP version in `composer.json` blocks them all, and they were counted as held back on purpose.

## [4.7.0] - 2026-12-19

### Added

- `Copy-LiveDatabase -Project` fetches a copy of a live database into the temp folder, outside the repo, with its secrets blanked on the host before the download (`-Blank`). `Remove-LiveCopy` deletes it, and `task shared:db:pull` and `shared:db:clean` run the two.
- `Remove-BackupTimer` takes away a backup timer a project no longer wants, leaving the copies it made.
- `Install-BackupTimer -SnapshotDays` also removes the deploys' database snapshots past that age, for a site whose privacy page says when deleted data is out of its backups.

### Changed

- The standards keep live data off the dev machine:
  - A deploy pulls none, and development runs on made-up data that `task db:seed` writes.
  - A copy of the live database is fetched only to look into a problem, with its secrets blanked, and deleted after.
  - A host whose daily copies also leave it keeps 3 days of them instead of 28.
- The standards ask for more of a database and its secrets:
  - A secret the app must read back is stored encrypted.
  - Passwords take argon2id with three passes instead of one.
  - Reads run on connections that can't write, and no connection trusts functions named in the database's own schema.

## [4.6.0] - 2026-12-18

### Added

- `Install-HostConfig -PhpPool <file> -PhpVersion <version>` installs a PHP site's own PHP-FPM pool, so the site can run as an account no other site shares. It refuses, changing nothing, a pool whose account doesn't exist, is root or www-data, or already runs another pool, and a host whose PHP-FPM has `opcache.validate_permission` off. A changed pool is tested before PHP-FPM reloads; a failure, or `Restore-HostConfig`, puts the previous one back.

### Changed

- The standards ask for less access on the host:
  - Each PHP site runs in a pool and as an account of its own, and what a deploy ships belongs to root. What it keeps in PHP's temporary or session folder sits in one only it can open, and Apache reads no `.htaccess` where it can write.
  - A service's binary, its plugin package and its folder in `/opt` belong to root, and its account owns only its data and backups.
  - A worker that opens uploaded files in another maker's tool runs as an account of its own, without the app's secrets.

## [4.5.0] - 2026-12-18

### Fixed

- On a self-hosted runner, `web.yml` and `e2e.yml` no longer upload `node_modules` to GitHub's cache each time a package changes, which could hold a run up for minutes: each job installs it from the runner's own npm cache. A project's own job that restores it by key finds nothing there now, and takes `./shared/.github/actions/node-install` instead.

## [4.4.0] - 2026-12-14

### Added

- `@jwill89/lint-web/tsconfig.app.json` turns on vue-tsc's `checkUnknownProps`: a template that gives a component a name it doesn't declare, such as a misspelled optional prop, fails the type-check, where the prop was dropped with no word of it. An HTML attribute a component passes on to its root element is still allowed. A project's type-check can raise findings when it takes the release, most of all at a wrapper that passes props on to another component without typing them, and everywhere in a config that sets `files` of its own; its own `vueCompilerOptions` can turn the check off (`lint/web/README.md`, What vue-tsc checks in a template).

### Changed

- `repo/osv-scanner.example.toml` passes over no advisory now, and shows how an entry is written. A project can drop its own entries for these:
  - minimatch's GHSA-g3hv-75wg-m249 and GHSA-c859-jr93-m5j4 and glob's GHSA-3g3m-2fjr-6pw4, once its `package.json` has the overrides the file gives, for js-beautify and workbox-build.
  - deepmerge's GHSA-gcqx-w48m-w2h4, which was withdrawn.

## [4.3.1] - 2026-12-14

### Changed

- `@jwill89/lint-web` needs typescript-eslint 8.75 and eslint-config-prettier 10.2 or newer, which a project's install brings in when it takes the release. Its presets report the same findings as before.
- `python.yml` and `e2e.yml` set uv up with `astral-sh/setup-uv@v10.4.2`, a bug-fix release. uv itself stays at the version their `uv-version` input names.
- The self-hosted runners' scaler talks to Docker through moby's client 0.6.4, a patch release. The runners build it at their next start.

## [4.3.0] - 2026-12-14

### Added

- `go.yml` takes `race-except`, for a package the race detector makes slow for nothing: its tests run without the detector, then those its line names, the ones that do several things at once, run under it. The coverage floor counts every run. A package that isn't in the module or a pattern that matches no test fails, so a rename can't leave a test unchecked. A database package whose tests each migrate an empty file went from 256 s to 21 s, with the same coverage. `standards/testing.md` says which packages may be in it; the rest stay under the detector.
- `go.yml` takes `embed-stand-in`, a file such as `web/index.html` put where the front end's build would go, so the Go job of a server that embeds its front end needn't wait for the web job, and the two sides can be separate areas. README.md's CI example shows both.
- `web.yml`'s `scripts` runs the scripts joined by `+` at the same time (`lint+typecheck+format:check test:coverage build`), each one's output printed whole as it ends. When one fails, the rest of its set still finish and report. A list without a `+` runs as before.

### Changed

- The golangci template sets `run.allow-parallel-runners`, so `task check` in one repo no longer fails with "parallel golangci-lint is running" while another repo's runs. `task shared:update` rewrites each module's `.golangci.yml` with it.
- `web.yml` runs `lint`, `typecheck` and `format:check` at the same time for a project that leaves `scripts` out.
- `repo/dependabot.example.yml` and `standards/packages.md` no longer hold vue-tsc at 3.3.13: 3.4.1 checks a template with a `//` in a static attribute, which 3.3.14 stopped checking. A project on 3.4.1 can drop its own skip of 3.3.14.

### Fixed

- `task push` no longer says CI failed when a newer push to the branch canceled the run it was following: it says the run was replaced, and that the newer one checks these commits too. A run canceled by hand, or with a job that had already failed, still fails.
- `task shared:runner:start`, and `task push` before it pushes, start the runners again when they were just stopping for want of jobs. They said the runners were running, and the pushed jobs then waited for runners that had gone. A start asked for while they run also keeps them up for another `IdleMinutes`.
- `dotnet.yml` builds with the SDK its `dotnet-version` input names on GitHub's runners too. Their image holds newer ones, and the newest was used, so a Dependabot branch was checked by .NET 11's analyzers and could fail on a warning no other run reports.

## [4.2.0] - 2026-12-13

### Added

- `@jwill89/lint-web/tsconfig.app.json` turns on three of vue-tsc's template checks, which Vue's checker for TypeScript 7.1 always makes: `strictVModel` reports a component's `v-model` bound to a ref that can't hold everything it hands back, such as a field that empties to `undefined` on a ref typed `number`, and `checkUnknownComponents` and `checkUnknownDirectives` report a component or directive a template names that is neither imported nor declared in Vue's `GlobalComponents` or `GlobalDirectives`. A project's type-check can raise findings when it takes the release, most of all where it registers a component for every template without declaring it; its own `vueCompilerOptions` can turn any of the three off (`lint/web/README.md`, What vue-tsc checks in a template).
- `task shared:web:audit`, `web.yml`'s audit step and `task shared:deps:alerts` read `effectiveUntil` in an `osv-scanner.toml`, OSV-Scanner's new name for `ignoreUntil`. They passed over it before, so an entry dated with it never ran out there. `ignoreUntil` is still read, though OSV-Scanner warns that it is deprecated, and where an entry has both, `effectiveUntil` decides, as it does for the scanner.

### Changed

- `repo/osv-scanner.example.toml` dates its entries with `effectiveUntil`. A project's own files can take the new name once it is on this release.

## [4.1.0] - 2026-12-13

### Added

- `task shared:runs-on:check`, which `task shared:docs:check` and `docs.yml` run too, fails a job in a repo's `.github/workflows` whose `runs-on` reads `CI_RUNNER` on any line but the two 3.0.0 gave (README.md, Self-hosted runners; runner/README.md, Windows jobs), naming its file and line. A project's own jobs on an older line still run Dependabot's branches, and a pull request from a fork since deleted, on the self-hosted runners, a Windows job as the machine's user.
- `task shared:runs-on:sync` (`repo/Sync-RunsOn.ps1`) rewrites the older lines, keeping the image each names, and the comment above one that names forks alone; `task shared:update` runs it, so a project takes the line with the release. It names any other line for the project to rewrite. Dependabot's branches then run on GitHub's runners, which counts against a private repo's Actions minutes.
- `task shared:artifacts:check` (`repo/Test-ArtifactRetention.ps1`), which `task shared:docs:check` and `docs.yml` run too, fails a step in a repo's `.github` folder that uses `actions/upload-artifact` without `retention-days`, or with 0, naming its file and line. GitHub keeps such an artifact 90 days unless the repo's settings say otherwise, and a private repo's count against the account's storage, from the self-hosted runners too. A project whose own jobs upload without it adds it: 1 for a build a later job takes, 7 for what explains a failure (`standards/docs-and-agents.md`, Working in a repo).
- `standards/docs-and-agents.md`: an artifact only one kind of run uses, such as the installers a release job attaches, is uploaded only on that run.

## [4.0.1] - 2026-12-11

### Fixed

- A job on the self-hosted runners could see the clock go back by up to a second or so, several times an hour, and fail a test that compares two readings of it: Ubuntu's `systemd-timesyncd` set the distro's clock to an NTP server's time while WSL set it to Windows'. `runner/setup-host.sh` now masks timesyncd, so the clock follows Windows' alone. A distro set up before takes it the next time `task runner:install` runs.

## [4.0.0] - 2026-12-10

### Changed

- `lint/go` requires Go 1.27.5, which fixes six advisories in Go's standard library (GO-2026-7037, GO-2026-7038, GO-2026-7039, GO-2026-7049, GO-2026-7051 and GO-2026-7052). `osv.yml` sets up the Go that `lint/go/go.mod` names, under `GOTOOLCHAIN=local`, to check whether a Go advisory's code is called; on 1.27.4 that check couldn't load a project whose `go.mod` asks for 1.27.5, and counted every Go advisory as called.
- `task shared:vuln` and `osv.yml` (`repo/Invoke-VulnerabilityScan.ps1`) run OSV-Scanner v2.7.1, which was v2.2.4. From v2.4.0 the scanner looks up the release of Go a `go.mod` requires only when its config sets `ScanGoModVersion`, and a config applies only to the lockfile in its own folder, so the script now scans each `go.mod` on its own, with a copy of the `osv-scanner.toml` beside it, or of none, that sets `ScanGoModVersion = true` unless the file sets it itself. A project changes nothing: an advisory against its Go release still fails the scan, and its `osv-scanner.toml` files, `ignoreUntil` included, are read as before. The other lockfiles are scanned together as before, so a repo with a `go.mod` sees one table of results for them and one for each `go.mod`; of these scans, one that went wrong decides the exit code, then one that found an advisory.
- `runner/toolchains.txt` records Go 1.27.5 in place of 1.27.4, so the job image bakes 1.27.5 once the runners are stopped and started. A project whose `go.mod` still asks for 1.27.4 downloads it in each job until it raises it.

### Fixed

- On Linux, `task shared:vuln` and `osv.yml` stopped with exit 2 and `panic: unexpected expr: *ast.KeyValueExpr` whenever they found a Go advisory to check, in place of listing it: OSV-Scanner v2.2.4's check of whether Go code is called (golang.org/x/tools v0.37.0) can't read Go 1.27's sources. v2.7.1 reads them, and lists the advisory.

### Security

- The runners' scaler is built with Go 1.27.5 (`runner/scaler/go.mod`, and `golang:1.27.5` in its `Dockerfile`), which fixes the four of those advisories its code reaches: GO-2026-7038, GO-2026-7049, GO-2026-7051 and GO-2026-7052. Stopping and starting the runners builds it.

## [3.0.3] - 2026-12-10

### Fixed

- A test's click could do nothing when the machine's clock stepped back, as a CI runner's virtual machine's does when it is set to its host's time: Vue Test Utils stamps an event with `Date.now() + 1`, and Vue drops an event stamped no later than when its listener was attached. `vitestDefaults` now loads `test/web/clock.js` in every test worker before Vitest starts (`execArgv: ['--import', ...]`), giving `Date.now` Node's monotonic clock, counted on from the wall clock's time when the worker started. `new Date()` still reads the wall clock, and fake timers still replace both. It holds in Vitest's forks pool, the default, and its threads pool, not in vmForks or vmThreads, which give each test file a `Date` of its own. A project whose own setup file sets the same clock can drop it.

### Removed

- `repo/osv-scanner.example.toml` no longer holds an entry for GHSA-fc5q-39xc-vjpf, picomatch's extglob advisory, which was withdrawn as not a security issue. OSV-Scanner no longer reports it, and lists a project's `osv-scanner.toml` entry for it as unused.

## [3.0.2] - 2026-12-07

### Changed

- `repo/osv-scanner.example.toml`'s entries for GHSA-g3hv-75wg-m249 and GHSA-c859-jr93-m5j4 name the minimatch 10.2 copy that remains, through editorconfig 3 (js-beautify, through `@vue/test-utils`), which only js-beautify's command line loads.

### Security

- `@jwill89/lint-web` requires `eslint-plugin-jsx-a11y-x` `^0.2.1`, which no longer depends on minimatch, so the React config stops bringing minimatch 10.2.6, the copy GHSA-g3hv-75wg-m249 and GHSA-c859-jr93-m5j4 affect, into a front end. Where nothing else holds a minimatch 10, OSV-Scanner lists those two `osv-scanner.toml` entries as unused; `@vue/test-utils` still brings one.

## [3.0.1] - 2026-12-01

### Changed

- `Install-ServiceBinary` and `Restore-ServiceBinary` refuse, before anything is sent, a `-Binary` or `-Database` that isn't an absolute path to a file (relative, ending in `/`, or with an empty, `.` or `..` part), a `-SnapshotPrefix` that isn't absolute, and a `-SnapshotSuffix` holding anything but letters, digits and `. _ @ -`.
- `Compress-DeployArchive -Item` refuses a name `-Content` refuses, such as one with a part starting with `-`, which tar read as an option.
- `Resolve-DeployConnection` and `Open-DeployConnection` refuse a `VpsHost` in brackets unless it is an IPv6 address.
- `Compress-DeployArchive` writes its archive, unless given `-Destination`, into the folder of the PowerShell process's own that holds `Expand-DeployTemplate`'s copies, and it goes with them, where it was left in the temp folder.
- `standards/deploy-and-ops.md`'s retry rule covers a run that never finished: the next deploy puts back what that run changed before it changes anything.

### Fixed

- A deploy after one that was cut off and never retried (the reconnect failed, or it ran with `-NoRetry`) took what that run had left for the state to roll back to. `Install-ServiceBinary`, `Install-HostConfig` and a vhost now put back what that run changed first, so `<Binary>.old`, the kept units and cron file, and the vhost's previous copy and the sites it replaced are those from before it, and `Install-ServiceBinary` keeps the snapshot that run took, the database before it.
- `Switch-RemoteDirectory`, `Publish-PluginRepository` and `Switch-RemoteItemSet` do the same for another deploy cut off after its swap: its previous folder or items go back first, with the files and vhost it changed, and `-OnRestore` runs, so the copy kept for a rollback is from before it.
- A retry of `Switch-RemoteDirectory` or `Publish-PluginRepository` after a swap that had finished failed with "The upload has no folder"; it succeeds, changing nothing.
- `Restore-ServiceBinary` and `Restore-HostConfig` could run beside a deploy of the same service still running on the host after its connection dropped; they wait for it, up to 30 minutes.
- A retry of `Install-HostConfig` after its step had finished took the workers it had started for those that ran before the deploy, so a failure then left every `-Service` running; it starts only those that ran before.
- When a cut-off attempt had Apache take its new vhost and the retry then failed, the vhost's file and sites went back but Apache stayed on the new one until its next reload; it reloads onto the previous one.
- `Install-BackupTimer` gave up after 10 minutes waiting for another run's lock, which a first run of the job can hold for 30; it waits 35. The line it prints from the job's first run is that run's own, never an earlier run's.
- A host name the SSH client can't resolve fails at once, saying so; OpenSSH's was waited out as the rate limit and tried again. A `VpsHost` that is an IPv6 address in brackets connects on OpenSSH, and a `HostKey` that is the key itself is no longer widened by a `KnownHostsCommand` in the user's own ssh config (OpenSSH 8.5 or later).
- `Send-File` and `Invoke-Upload` could report an upload as done when the SSH client stopped taking the file part way; they fail.
- The self-hosted runners' loop (`task shared:runner:start`) ran its upkeep on every 30-second pass when a toolchain refresh was due and something before it failed, such as emptying a cache or asking GitHub for the runner's release. An upkeep that fails anywhere, the refresh included, is tried again six hours later, and `supervisor.log` says why.

### Security

- On a Linux or macOS machine another user could read `Expand-DeployTemplate`'s filled copies, through a folder named for the process ID that they could make first, and the deploy archive `Compress-DeployArchive` left in the temp folder. Both now go in a folder of the process's own under a name no one can guess, open to its user alone.

## [3.0.0] - 2026-12-01

A major. A front end drops `@vue/eslint-config-prettier`, `eslint-plugin-prettier` and any `eslint-disable` that names `prettier/prettier`, turns off all three palette rules in its token file, and passes over GHSA-c859-jr93-m5j4 in its `osv-scanner.toml`; a smoke check that relied on following a redirect names the address that answers; and a backup folder already on the host must be its owner's alone (mode 0700).

After the update, `task check` can raise findings from the stricter ESLint, Stylelint and golangci configs, from `TZ=UTC` in the specs, `noUncheckedIndexedAccess` on the Node-side files, `dotnet.yml`'s warnings as errors and the Pester suites `pwsh.yml` now runs; the first deploy shows whether the host has `flock` and a wheel for every Python requirement.

### Added

- `@jwill89/lint-web`, `@jwill89/lint-web/react` and `@jwill89/lint-web/js` have type declarations, as `/prettier` has, so a type-checked `eslint.config.ts` imports them without TS7016.
- The golangci template turns on `nolintlint`: a `//nolint` that names no linter, gives no reason after `//`, or excuses nothing fails `golangci-lint`. `task shared:update` rewrites each module's `.golangci.yml` with it.
- `test/web`'s `vitestDefaults` runs every spec with `TZ=UTC`, as `standards/testing.md` already said. A spec that passed only in the desk's own zone fails until it reads the clock in UTC, or pins the zone it needs.
- `repo/Utf8Output.psm1` exports `Get-GitOutput`, which runs git with `core.quotePath` off, reads its output as UTF-8 and throws with git's message when git fails.
- `Invoke-DependencyCheck.ps1 -Update` takes `-Entry`, the updates an earlier `-PassThru` returned, in place of a scan of its own, and with `-PassThru` returns the ones it really took. `task shared:deps:update` checks again only the folders it touched, and names any update something held back.
- `go.yml` takes `shared-path`, as the other workflows do, and `vet-goos`: other GOOS values `go vet` checks the module for, such as `windows` for a module with a Windows build.
- `dotnet.yml` takes `dalamud-sha256`, which holds the Dalamud archive to one checksum; without it the job takes whatever `latest.zip` holds, as before.
- `e2e.yml` takes `traces-name`. The failures' traces go up as `e2e-traces-` and the suite's folder by default, so two suites in one run keep apart, and a run done again replaces its earlier attempt's.
- `ci/Invoke-CiCheck.ps1` takes `-Variable`: more variables whose values a project's own check may record in the report, beside the ones the shared workflows set.
- README.md (Adding it to a project, Vulnerabilities) shows a weekly scan: `osv.yml` called on `schedule` from a workflow file of its own, so a new advisory against a lockfile nobody changes shows between pushes.
- `SharedDeploy` runs on Linux, WSL and macOS, through OpenSSH. `Open-DeployConnection` holds one OpenSSH master there (`ControlMaster`, `ControlPersist`), and every remote command and every transfer, whatever its size, rides it, with the host key checked strictly against the pin, whatever the user's own ssh config says, and the master's socket in a folder of the connection's own under the first of `$XDG_RUNTIME_DIR`, the temp folder and `/tmp` whose path a socket can take. The client is chosen by platform, plink on Windows and OpenSSH elsewhere, or by `-Transport Plink|OpenSSH` on `Open-DeployConnection` and `Resolve-DeployConnection`, a `Transport` setting, or `$env:DEPLOY_TRANSPORT`; Windows' own ssh can't share a connection, so OpenSSH is refused there. On Windows nothing changes: a project's `deploy.config.ps1` and deploy script need no edit. To deploy from Linux or WSL, a developer installs PowerShell and keeps the key in OpenSSH's form, owner-only, pointing `KeyPath` (or `$env:DEPLOY_KEY_PATH`) at it; deploy/pwsh/README.md (Deploying from Linux or WSL) has the steps.
- `test/pwsh/Invoke-PesterSuite.ps1` runs a repo's Pester suites, every `*.Tests.ps1` it tracks or would add, on a pinned Pester, and with a floor holds them to the share of the repo's PowerShell commands they run. `task shared:test:pwsh` runs it (`FLOOR=`, `TAG=`, `EXCLUDE_TAG=`), and so does a new Pester step in `pwsh.yml`, which takes `pester-version` (5.9.1), `coverage-floor`, `exclude-tag` and `tests`. A project that calls `pwsh.yml` now has its suites run there; one with none passes, and `tests: false` turns the step off.
- `standards/testing.md` has a PowerShell row and a Pester section: suites in `tests/`, in the folder of what they test, named `<Name>.Tests.ps1`; Pester pinned; a coverage floor held the same in `pwsh.yml` and `task check`; a script run in Pester's own process where it can; a module's outside calls mocked at its seams; and shell bound for a host replayed as root on a real Linux, tagged `RemoteShell`, its runs cut off and retried. A project with PowerShell suites sets its floor.
- `HostKey` also takes the host's key itself, the line of its `.pub` file, and a fingerprint as PuTTY or `ssh-keygen -l` prints it, with the key's type. A `SHA256:` pin of the host's ed25519 key, as most are, works unchanged on both clients; on OpenSSH a bare fingerprint is checked against the ed25519 key, with OpenSSH 8.5 or later, so a pin of another key gives its type or is the key itself.
- The self-hosted runners' job image holds the toolchains the shared workflows set up, where each setup step looks first: Go 1.27.4, Node 26.14.0, uv 0.13.5 with Python 3.14.9, the .NET 10.0.404 SDK, Pester 5.9.1 and PSScriptAnalyzer 1.25.0. A job there downloads none of them; a version the image lacks downloads as before. `runner/toolchains.txt` records each version with its archive's SHA-256, which the image build checks, and the runner loop bakes the newest release of each line beside it once a week, saying in `supervisor.log` what moved. `task shared:runner:status` lists what is baked.
- `pwsh.yml` looks for PSScriptAnalyzer and Pester at their pinned versions before it restores them from GitHub's cache or installs them, and skips both where the runner already holds them, as the self-hosted runners' image does.
- `repo/osv-scanner.example.toml` passes over GHSA-c859-jr93-m5j4, published 2026-12-01: `minimatch.escape()` in the minimatch 10.2.6 that `eslint-plugin-jsx-a11y-x` brings through `lint/web`, which never calls it and whose newest release still requires `^10.2.5`. A front end's `osv` job and `task shared:vuln` fail on it until its `osv-scanner.toml` holds the entry.

### Changed

- On the self-hosted runners, `setup-dotnet` takes the baked .NET SDK that satisfies `dotnet-version` without asking online for a newer one, so a new SDK reaches a job there within a week, with the toolchain refresh; and `uvx` with no Python asked for runs on the baked Python 3.14, where it ran on Ubuntu's 3.12.
- The runner loop gives a new job image the tag jobs start on only after a container of it, with no network, has run each baked tool and the runner; a build that fails, a checksum that doesn't match, or a failed check leaves jobs on the image they had, and `supervisor.log` says why, with the end of the build's log.
- `lint/web`'s ESLint configs raise three rules from warn to error: `no-console` in all three (`console.warn` and `console.error` stay allowed), `vue/no-v-html` in the Vue config, and `react-hooks/exhaustive-deps` in the React config. A `console.log`, a `v-html` or an effect's missing dependency that passed as a warning now fails the lint; fix it, or turn the rule off at that line with the reason.
- `@jwill89/lint-web`'s default export includes `vueConventions`. A project that didn't list it now gets its rules (`<script setup lang="ts">` only, typed refs, macros in order, a `type` on every button, no inline styles, no unregistered components) and may see new findings; one that lists it after the base can drop it, and keeping it changes nothing.
- No ESLint config reports formatting. The Vue config ends with `eslint-config-prettier`, as the React and plain-JavaScript configs do, in place of `@vue/eslint-config-prettier`, which ran Prettier inside ESLint as `prettier/prettier` at warn; the project's `prettier --check` stays the format check. Remove `@vue/eslint-config-prettier` and `eslint-plugin-prettier` from the front end's `devDependencies`. An `eslint-disable` comment that names `prettier/prettier` now fails with "Definition for rule 'prettier/prettier' was not found", so delete it.
- `paletteRules()` in `@jwill89/lint-web/stylelint` refuses a literal color in `oklch()`, `oklab()`, `lab()`, `lch()`, `hwb()` and `color()`, as it did in `rgb()` and `hsl()`; a token through `var()`, `color-mix()`, and black and white stay allowed. The token file turns all three palette rules off, as `lint/web/README.md` now shows: `color-no-hex`, `color-named` and `declaration-property-value-disallowed-list`, where the README's example turned off only the first.
- `@jwill89/lint-web/tsconfig.node.json` extends `@vue/tsconfig`'s base and adds `noUncheckedIndexedAccess`, as `tsconfig.app.json` has. vue-tsc on the Node-side files (`vite.config.ts`, `playwright.config.ts`, e2e helpers) may ask for a guard where one indexes an array or a record.
- `vitestDefaults`' default `include` takes `.tsx` specs too (`src/**/*.{test,spec}.{ts,tsx}`), so a React app's component specs run without an `include` of its own.
- `test/php/phpunit.xml.dist` sets `ignoreIndirectDeprecations="true"` on `<source>`: a deprecation that a package triggers inside its own code no longer fails the suite, while one the project's code triggers still does. Copy the attribute into the project's `phpunit.xml`.
- `lint/python/ruff.toml` allows `assert` in `*_test.py` as well as `test_*.py` and `conftest.py`.
- Standards whose marks claimed a check that fails no build are marked `[review]`: no-restricted-imports (components.md), knip (packages.md), axe in a component spec (testing.md), PHPStan's strict-rules and level (code-style.md, security.md), the PHP tools' target version, mypy's overrides, and the `[CI]` marks that no shared workflow checks (code-style.md, api-and-realtime.md, packages.md, components.md, docs-and-agents.md). A project's own AGENTS.md that cites them needs no change.
- `standards/code-style.md`: errcheck's rule says what it excuses (response writes and its own defaults) and that a blank discard's reason is checked in review; C# builds hold 0 warnings through `dotnet.yml`'s `warnings-as-errors`, on by default, and `TreatWarningsAsErrors` everywhere else; TypeScript's `lib` is ES2022 with the DOM, as `tsconfig.app.json` sets it.
- `standards/testing.md`: Vitest specs live in `src/__tests__/`, never beside the code, and an app with one `tsconfig.json` leaves `src/__tests__` out of it. The front-end API client's rule lives once, in `api-and-realtime.md` (Front-end client): one framework-free client module, with every backend path a typed function there, called from composables. Rules stated twice (the suppression's reason, the kit's timing, axe on the main pages, finding elements by role) now live once, with links from the other files.
- `standards/README.md`'s example AGENTS.md lines cite the real headings: "End-to-end (Playwright)", "Vitest (Vue, React and TypeScript)" and "Color and contrast".
- `task shared:lint:scripts` runs PSScriptAnalyzer 1.25.0, the version `pwsh.yml` pins, instead of whichever one is installed; it fails with the install command when 1.25.0 is missing.
- `task shared:docs:check` and `docs.yml` (`Test-SharedVersion.ps1`) also fail a submodule that isn't on the commit of the release its `VERSION` names, such as one moved past the tag: they read the tag's commit from the submodule's origin, falling back to a local copy of the tag with a warning. A repo that calls no shared workflow is still not compared.
- `test/php/coverage-check.php` fails a clover report that counted nothing, which it read as 100%, and stops with its usage on an option it doesn't know or a second report path, which it ignored, so a misspelled floor no longer holds nothing.
- `Invoke-DeployBundle` holds a lock on the host for its whole run (`flock` on `~/.shared-deploy/<key>.lock`), so a retry after a dropped connection, or a second deploy of the same archive, waits up to 30 minutes for the earlier run to end. Each step runs in a subshell of its own, so a variable, a trap or an `exit` in a project's own step stays in that step. The host needs `flock` (util-linux).
- `Install-ServiceBinary` keeps the previous units, and a record of each change, in `/var/lib/shared-deploy/<first ServiceName>.service`, which only root can read, instead of `<name>.old` beside the binary, and `Restore-ServiceBinary` puts back what that record lists, a unit the deploy added stopped, disabled and removed. `<Binary>.old` stays beside the binary. Any failure after the stop, in `-BeforeStart` or the install included, now puts the binary, units, enabled services and vhost back and starts the services on them, where only a failed start did, and `-OnRollback` runs on every such rollback. The snapshot is named by the host's clock, and the units go in LF-only. Before anything stops it checks that `-Owner`'s user and group exist, that curl is there for `-HealthUrl`, and that neither the binary nor `<Binary>.old` is a link.
- `Install-ServiceBinary -HealthTimeoutSeconds` and `Install-HostConfig -HealthTimeoutSeconds` count seconds by the clock, where each try counted as one and a slow answer stretched the wait up to three times; `Install-ServiceBinary` also gives up at once when the service has failed for good, as `Install-HostConfig` did.
- `Switch-RemoteDirectory` and `Publish-PluginRepository` install each `-File` only where it differs, mode 644, and keep its previous copy and their record in the SSH user's `~/.shared-deploy/swap-<key>` instead of `<file>.old` beside it. A failure after the swap, or `Restore-RemoteDirectory`, puts back only what that deploy changed, and removes a file it added. A `<file>.old` an earlier release left beside a live file is no longer read or written: remove it by hand.
- `Install-BackupTimer` no longer chowns `-Directory`. A folder already there must belong to `-Owner` and be closed to everyone else (mode 0700), and a link there is refused; otherwise the deploy stops, saying to run `chown <owner>:<group> <dir> && chmod 700 <dir>` once the folder holds only backups. A missing one is still made 0700 for `-Owner`. Its previous copies and record live in `/var/lib/shared-deploy/<Name>-backup.timer`, and an install cut off before its first run is put back and installed again by the next run, first run included, where that run saw it as unchanged.
- `Backup-RemoteDatabase` always snapshots under umask 077, and without `-Owner` as the database file's own user and group (`runuser`), where it wrote as root. That user must be able to write the snapshot's folder, or the step stops with exit 3. A retry of the same deploy keeps the snapshot it already took, instead of taking one of a database it may have migrated, and a database that is a link is refused.
- `Install-PythonEnvironment` installs with `uv pip install --no-build`, so a requirement with no wheel for the host fails the deploy before the swap: pin a version that ships one. It compiles the folder's bytecode as `-Owner` (`runuser`), which must be able to write the new folder, as it can when the swap has the same `-Owner`.
- `Invoke-SmokeCheck` no longer follows redirects: a URL that redirects answers its 3xx. Point each check at the address that answers, or give it the redirect's `Status`.
- `Install-HostConfig` enables and starts a new `.path` or `.socket` unit, as it did a new timer.
- `Send-File` uploads under umask 077, so a new file is 0600. `Send-FileVerified` gives the staged copy the live file's mode and owner before it renames it in, and removes it when the upload fails.
- `Compress-DeployArchive` writes its names in UTF-8 (`hdrcharset`), so a name with a letter outside ASCII arrives as it is, and counts the files it packed instead of reading the archive back, except with `-Exclude`.
- `Expand-DeployTemplate` gives each filled text a path of its own, so the same template filled twice keeps both copies, and removes its temp folders when PowerShell exits.
- `Copy-LiveDatabase` downloads the snapshot compressed: the host gzips it to `<Snapshot>.gz`, as the snapshot's user, and the download is decompressed and checked against the snapshot's own SHA-256 before it replaces the local database.
- `Switch-RemoteItemSet` copies the items from the upload into its staging folder, where it moved them, so the upload keeps them for a retry; while the step runs, the items take twice their room on the host. A failure after the swap, and `Restore-RemoteItemSet`, now remove an item the deploy added, as the step's record in the SSH user's `~/.shared-deploy/items-<key>` lists it, where they left it live.
- Every shared workflow sends a pull request from another repo, one whose repo is gone, and a Dependabot branch's pushes and pull requests to GitHub's `ubuntu-24.04`, never to the runners `CI_RUNNER` names. A project's own job takes the new `runs-on` line from README.md (Self-hosted runners), and a Windows job the one in runner/README.md (Windows jobs).
- `dotnet.yml`'s `warnings-as-errors` is true by default, so a plugin's build fails on any warning, the analyzers' and the code style's included. A plugin not there yet passes `warnings-as-errors: false` and lists the gap in its AGENTS.md.
- `dotnet.yml` runs the tests in Release, as it builds, and keeps NuGet's packages between runs.
- `go.yml` runs its tests and coverage floor through `test/go/Invoke-GoCoverage.ps1`, as `task shared:go:coverage` does: one check, "Tests and coverage floor", where there were two.
- `php.yml`'s `before` and `go.yml`'s `build` run under `set -euo pipefail`, as `e2e.yml`'s `setup` and `python.yml`'s `before` do: a command that fails partway fails the step.
- `web.yml` and `e2e.yml` install the front end through one shared step, with the same cache keys, which take in the file `node-version-file` names, where they hashed `<dir>/.nvmrc` whatever it named: a new Node version in that file installs afresh.
- `web.yml`'s upload fails when `artifact-path` matches nothing, and `web.yml`'s and `python.yml`'s uploads replace an earlier attempt's; `python.yml` keeps its artifact a day, as `web.yml` does.
- `python.yml` fails at once when `cache-path` is set and `cache-key-files` matches no file, since the cache's key would never change.
- `changes.yml` fails when a job of the calling workflow asks for an area its list doesn't have, rather than that job never running. A push is compared with the newest of the branch's last 20 passing commits that is an ancestor of it, so a force-push no longer runs every job.
- `docs.yml` keeps markdownlint-cli2's packages, and `pwsh.yml` PSScriptAnalyzer, between runs.
- `golangci-sync` (`task shared:golangci:sync`) keeps a `.golangci.local.yml`'s disable of a linter the template doesn't enable, one of golangci-lint's standard set such as `errcheck`, which it dropped; the module's `.golangci.yml` then turns it off. A module with such a disable fails the config check until it syncs.
- The self-hosted runners' job image takes NuGet's and uv's caches onto the shared cache volume, pulls its base image afresh at each build, and rebuilds only its last layer for a new runner release.
- The runners' config `Name` may be at most 32 long when it lists `WindowsRepos`, since the Windows scale set adds `-windows` to it.
- The Windows scaler makes each job's runner folder from the release's few top-level files and junctions to its `bin` and `externals`, where it copied the whole release, about 250 MB, for every job.
- `Invoke-ScriptLint.ps1` (`task shared:lint:scripts`, `pwsh.yml`) leaves `PSUseDeclaredVarsMoreThanAssignments` out on a `*.Tests.ps1` file, since Pester sets a variable in `BeforeAll` for its `It` blocks to read, which the rule takes for unused.
- `Resolve-DeployConnection` and `Open-DeployConnection` refuse a `VpsUser` or `VpsHost` that could read as one of the SSH client's options: a user is letters, digits, `_`, `.` and `-`, not starting with `.` or `-`, and a host a name or address. A working config already meets this.
- The deploy module's uploads and downloads (`Invoke-Upload`, `Send-File`, `Send-FileVerified`, `Get-File`, `Copy-LiveDatabase`, `Copy-LiveFolder`, `Sync-LiveFolder`) copy the bytes between the file and the SSH client's pipes themselves, where `Start-Process` redirected them. Nothing a project sees changes on Windows; off Windows that redirection copied them as text.
- `Compress-DeployArchive` and `Sync-LiveFolder` use the tar on PATH off Windows: GNU tar on Linux, which writes ustar without bsdtar's `--options`, and bsdtar on macOS. `Resolve-TarTool` says which it returns.
- Off Windows, `Sync-LiveFolder` keeps a name Windows can't hold (a `:`, a trailing dot), and on Linux one that differs from another only in case too. It skipped both everywhere, and still does on Windows.
- `Copy-LiveDatabase` notices a local database another process holds open off Windows too: from `/proc` on Linux, through `lsof` on macOS.

### Deprecated

- `Install-ServiceBinary -UnitBackupDirectory` and `Restore-ServiceBinary -UnitBackupDirectory` are no longer used and print a warning. `Restore-ServiceBinary -Unit` and `Restore-RemoteDirectory -File` are no longer needed, since the deploy's record lists what it changed, and `Backup-RemoteDatabase -Umask` changes nothing. Scripts that pass them still run.

### Fixed

- The deploy module refuses a name with an empty part (`deploy//x`, `dist/`) wherever it takes a plain relative name (archive paths, `-Item`, `-File`), as its message always said, where it let one through, and a name with a part starting with `-`, which tar or a command on the host would read as an option.
- An `-AfterStop` or `-BeforeStart` of `Install-ServiceBinary`, or an `-AfterSwap` of `Switch-RemoteDirectory`, `Publish-PluginRepository` or `Switch-RemoteItemSet`, that ends the step with `exit 0` now fails the deploy once everything is put back, where the deploy went on as if the step had succeeded.
- `Resolve-PuttyTool` off Windows says plink isn't found and how to install it, where it failed reading drive C.
- `Install-HostConfig` notes the workers that ran before the deploy beside its record, so a retry whose cut-off attempt left a worker failed on the new unit starts it again on a rollback, where it stopped it.
- `Install-BackupTimer` prints the job's own last line after its first run (`journalctl -t`), where it printed systemd's "Finished" line.
- `Invoke-DeployBundle` records a run as deployed before it removes its staging, so a retry of a run cut off between the two, after every step had finished, says it is already deployed, where it failed saying the upload was missing.
- `@jwill89/lint-web/stylelint/tailwind` accepts Tailwind 4's syntax: `@apply p-4` no longer fails `at-rule-prelude-no-invalid`, and a value with `--alpha()`, `--spacing()` or `theme(--x)` no longer fails `declaration-property-value-no-unknown`. Tailwind 3's dotted `theme(colors.gray.200)` still fails `value-no-invalid`; write `var(--color-gray-200)`.
- `task shared:push` no longer prints "CI passed" when gh couldn't list the pushed commit's runs: it says the verdict is unknown. It stops when `git fetch` fails, no longer stops between the dependency commit and the push where gh or Windows' scheduled tasks are missing, commits a changed `Directory.Packages.props` with the updates, and scans for updates once, then checks only the folders the updates touched, instead of three full scans.
- A git that fails (a dubious ownership, no repo) now stops `task shared:lint:scripts` and `pwsh.yml`, `task shared:vuln` and `osv.yml`, `task shared:deps`, `task shared:deps:alerts` and `task shared:update`, where it read as no files, no lockfiles or nothing to update.
- `task shared:deps:update` and `task shared:push` raise only a plain `^X.Y.Z`, `~X.Y.Z` or `X.Y.Z` range, alone or inside an `npm:` alias, which keeps naming the package it aliases. Any other range (`>=1.2 <2`, `1.x`, `*`, `a || b`) is left as written and named, where it became a bare version and an alias lost its package. They drop only the lockfile entries under the folder's own `node_modules/`, never those of a package linked from `../shared`.
- `task shared:deps` leaves out an npm dependency named by alias, path, git, URL or workspace, and counts it apart, where it looked up a package of the alias's name.
- `task shared:deps:update` recompiles the Python requirements of a folder two or more levels deep on Windows, where it raised the `.in` floor and compiled nothing; an entry with no compiled file beside it now stops the update before any floor is raised.
- `task shared:deps` names, as a warning, a folder npm outdated, `go list`, `composer outdated` or gh couldn't answer for, where each read as up to date. It asks Go only about a module's direct requirements, takes the newest npm release in a major by version rather than by the registry's order, compares an action pinned to an exact release (`setup-uv@v10.4.0`) with the latest release, skips a commented-out `uses:` line, and keeps PyPI's releases apart for each Python version. A failed `composer bump` stops `task shared:deps:update`.
- `task shared:vuln` and `osv.yml` build OSV-Scanner once with `go install`, into a folder of its version in the user's cache, and run it as itself, so a scan that went wrong exits with the scanner's own code (127 or 128) instead of 1, which read as an advisory found.
- `task shared:deps:alerts` reads `osv-scanner.toml` as `task shared:web:audit` and OSV-Scanner do: an entry runs out at the start of its `ignoreUntil` day, where it stayed active through it; the first entry of an id is the one that counts; and an `ignoreUntil` in quotes stops it.
- `task shared:update` stops when fetching shared-tooling's releases fails, where it went on with the tags it had. Its `-SkipInstall` help says that each front end's `tsconfig.vitest.json` is still written.
- `task shared:repo:check` and `task shared:changelog:links` compare case-sensitively, so a file that differs only in case is reported or rewritten, and `task shared:changelog:links` stops when git can't list the tags.
- `task shared:web:audit` and `web.yml` read npm's report as UTF-8.
- A remote step is retried only when the SSH client itself reports a lost connection, or the held connection's holder or master has gone. A step that failed with "connection refused" in its own output (a `journalctl` dump) was taken for a dropped connection and run again.
- A host key the SSH client refuses (not cached, changed, or not the `HostKey` pin) fails at once, saying so and how to check the pin, where it waited 35 seconds as if it were the rate limit.
- Every restart in `Install-ServiceBinary`'s and `Restore-ServiceBinary`'s rollbacks clears systemd's start limit first (`systemctl reset-failed`), as `Install-HostConfig`'s did.
- A retried `Switch-RemoteDirectory` or `Publish-PluginRepository` carries on from where its cut-off attempt stopped, where it stopped with "The upload has no folder" once the folder was staged, and `Publish-PluginRepository` refused its own version once the swap had happened.
- A retried `Switch-RemoteItemSet` carries on from where its cut-off attempt stopped: before the swap it starts again from the upload, once the renames began it finishes them and runs `-AfterSwap` again, a rollback that was under way is finished, and a swap that had finished isn't made again. A retry failed with the items missing from the upload, and after the swap said the live items weren't touched.
- `Get-DeployRelease` stops when git can't list, resolve or count the release, and `Assert-CleanWorkingTree` reads git's listing as UTF-8 with paths unquoted.
- The names, hashes, modes and paths the deploy functions check (`-Sha256`, service names, `-Mode`, `-Name`, a backup timer's paths and the rest) no longer pass with a trailing newline, and a service name can't start with `-` or `.`.
- `test/go/Test-CoverageFloor.ps1`, and so `go.yml` and `task shared:go:coverage`, fails a floor above 0 when the profile counts no statement, where it reported 100%.
- `task shared:ci:report -- -OutDirectory <folder>` refuses a folder that isn't empty, where it emptied whatever folder it was given; only its own temp folder is emptied.
- The CI report matches each job's report by its name as well as its runner, so two jobs on a runner of the same name no longer swap reports.
- `changes.yml` runs every area when git can't list the changed files, where a failed listing could pass as no change.
- `e2e.yml`'s Go cache follows the app's own `go.sum`, not shared-tooling's too.
- `task shared:runner:stop`, and the runners' stop after an idle hour, shut the distro down when GitHub can't be reached, where they left it running; the next start deregisters the runners left.
- The runners' six-hourly upkeep restarts the Windows scaler on a new runner or build only once no Windows job is running, where it ended a running job, and removes the older runner only after the restart.
- Emptying the Linux jobs' cache removes a stopped job's container first, and a cache Docker keeps is noted in supervisor.log rather than failing the start.
- A WSL that doesn't list its distros, or a scaler container left from an earlier run, can no longer hold the runners' start, status or stop forever.
- The runners' scaler starts a waiting job as soon as a place frees, even between two of its polls; no longer counts a quick job as a failed runner; no longer starts a second runner for a job whose runner exited before GitHub said the job completed; and retires an idle runner an earlier scaler left.
- `Install-CiRunner` runs the distro's setup script from a file with no input, so nothing in it can read the rest of the script.
- `task shared:push` names a branch with a letter outside ASCII as it is, in "tracks no remote branch" and in the remote branch it pushes to, where a console that isn't UTF-8 garbled it.

### Security

- `Install-BackupTimer` ran `chown` as root on `-Directory`, which by default sits in a folder the app's user can write, so that user could plant a link there and take any path; it chowns nothing now.
- `Install-ServiceBinary` and `Restore-ServiceBinary` no longer copy or install units through a folder the service's user owns, where a planted `<unit>.old` became a unit root ran, and `Switch-RemoteDirectory`'s `-File` copies no longer sit beside the live file, where a planted link turned root's copy into a write elsewhere.
- A database snapshot is put back as the database's own user, refusing a database or snapshot that is a link, where root followed both, and `Install-ServiceBinary` refuses a binary or `<Binary>.old` that is a link.
- `Install-PythonEnvironment` no longer has root run the environment's Python, which the service's user owns.
- `Send-FileVerified` no longer leaves a 0600 file 0644 and the SSH user's.
- `Copy-LiveDatabase`, `Get-DeployedRelease` and `Set-DeployedRelease` pass their values to the host as shell variables instead of in the command's text.
- With `fontawesome`, `web.yml` and `e2e.yml` install with `--ignore-scripts`, remove the registry token (even when the install fails), and only then run the packages' and the project's install scripts, in `npm ci`'s order: no package's code can read the token.
- With `fontawesome`, a pull request from another repo restores neither the cached `node_modules` nor npm's download cache, which hold the Pro packages.
- The CI report records the values of only the variables the shared workflows set (and `-Variable`'s), where it recorded any whose name didn't look secret, and shows a URL's user and password as `***` in what a check prints and records.
- The self-hosted runners won't start while a public repo in their config lets an outside contributor's pull request run its workflows without approval; the refusal names each such repo and the setting.
- A job on the self-hosted runners runs on a network where job containers can't reach each other, without raw sockets or device nodes, and with at most 8192 processes and threads.

## [2.19.7] - 2026-12-01

### Fixed

- `task shared:update` works in a project whose path has a letter outside ASCII, such as an accented one. There it moved only the submodule: the workflow refs and the repo files stayed as they were, and the reinstall stopped with "Cannot find path". The move to this release works too, since the release's own copy does everything after the checkout. `Sync-RepoFiles.ps1`, run without `-Path`, now finds such a project as well.
- The tasks and workflows that list a repo's files no longer pass over one whose path has a letter outside ASCII. `task shared:ci:changes` and `changes.yml` count it toward its area, `task shared:lint:scripts` and `pwsh.yml` lint it, `task shared:vuln` and `osv.yml` scan it, `task shared:deps`, `task shared:deps:update` and `task shared:deps:alerts` read it, and `task shared:push` commits the updates taken in it.
- `task shared:ci:report` shows run titles and failed-step logs as they are, where a console that isn't UTF-8 garbled any letter outside ASCII, and finds the runs of a branch whose name has one. `Invoke-CiCheck.ps1` keeps such letters in a check's output and in the files its findings name on a Windows runner too.

## [2.19.6] - 2026-11-30

### Added

- `standards/docs-and-agents.md` (Working in a repo): everything a repo holds is written in American English, its docs, comments, commit messages and user-facing copy, and its code's identifiers, file names, CSS classes, tokens and API fields (`color`, not `colour`). A name something else defines keeps its own spelling, such as GitHub's `cancelled()`. `naming.md` and `comments.md` point to it.

### Changed

- shared-tooling's own text is in American English. Two headings a project's AGENTS.md may cite are renamed: accessibility.md's "Colour and contrast" is now "Color and contrast", and css.md's "Tokens and colour" is now "Tokens and color". The `.gitattributes` and golangci template comments change their spelling too, and `task shared:update` re-syncs both into a project, as it always does.

## [2.19.5] - 2026-11-29

### Fixed

- The self-hosted runners no longer hang on a WSL distro that doesn't answer. WSL can list the distro as running when it never ran its init, and every command sent into it then waited forever: the runner loop never started the scaler, `task shared:runner:start` and `task push` waited without end, and `task shared:runner:status` stopped part-way. Every call into the distro now has a time limit. A start shuts down a distro that doesn't answer within a minute and starts it again, which `supervisor.log` notes; `task shared:runner:start` fails after its ten minutes; `task shared:runner:status` says the distro doesn't answer; and `task shared:runner:stop` shuts it down without asking its Docker first. The runners take it when they next start from shared-tooling's own checkout.

## [2.19.4] - 2026-11-27

### Added

- The self-hosted runners stop themselves once no job has run for an hour, as `task shared:runner:stop` does, so runners left started don't hold WSL's memory. The runner config's new `IdleMinutes` sets the wait, and 0 keeps them running until a stop; `task shared:runner:start` starts them again. The runners take it when they next start from shared-tooling's own checkout.

### Fixed

- `task shared:push` and `task shared:deps:update` no longer leave an npm lockfile that `npm ci` refuses. An in-range update to one `@types/` package, such as `@types/node`, made the lockfile lose other `@types/` packages that only a package left as it was needs, so CI's install stopped with `Missing: @types/json-schema@7.0.15 from lock file`. An update now moves only the package and the packages of its scope pinned to it by exact versions, as Tiptap's are, which still move together. The lockfile is then checked with `npm ci --dry-run`, resolved again with `npm install --package-lock-only` when it fails, and the step stops before anything is committed when it still fails.
- The self-hosted runners hand the memory the jobs' file cache holds back to Windows. Linux kept every file a job read cached in the jobs' slice until the slice reached `Memory`, so after a few jobs WSL's VM held about 13 GB while the running jobs used about 3 GB. Every 30 seconds the runner loop now reclaims the cache the running jobs haven't read again lately, and all of it once none is running, without swapping out a job's own memory. The runners take it when they next start from shared-tooling's own checkout.

## [2.19.3] - 2026-11-22

### Changed

- `repo/dependabot.example.yml`'s `github-actions` block ignores `jwill89/shared-tooling*`. Dependabot no longer opens a pull request for each shared workflow a project calls, each moving one `uses:` ref ahead of the `shared/` submodule. The block also groups the other actions' minors and patches into one pull request, as the other ecosystems do. A project copies the block's `groups` and `ignore` into its `.github/dependabot.yml` and closes any such pull requests still open; `standards/packages.md` (Updates) has the rule.

### Fixed

- The self-hosted runners hold `MaxJobs`. GitHub treats the capacity each poll reports as a hint, and the scaler started a runner for every job GitHub assigned. A burst of pull requests then ran 25 jobs on a limit of 7, and the shared CPUs and memory slowed every job to a crawl. Now the scaler starts no runner past `MaxJobs`, and a job GitHub assigns beyond it waits until a running job ends. `scaler.log` notes when jobs wait. The runners take it when they next start from shared-tooling's own checkout.
- `task shared:runner:stop` prints one warning that lists the runners GitHub still counts as running a job, where it printed GitHub's refusal once per runner. Those runners are deregistered at the next start.

## [2.19.2] - 2026-11-20

### Fixed

- `task shared:ci:share` runs the command it was given: a command with one argument, its default `task test` among them, reached the program a character at a time (`task t e s t`).

## [2.19.1] - 2026-11-20

### Changed

- The self-hosted runners hold the running jobs to `Cpus` of the distro's processors as a cpuset, where a CPU quota froze every running job at once whenever the jobs together had spent it, and `Cpus` is now a whole number. Each job is told its share of those CPUs, the config's new `JobCpus` (by default `Cpus` shared evenly between `MaxJobs`), in `CI_CPUS`, `GOMAXPROCS` and `DOTNET_PROCESSOR_COUNT`, so its tests run as many workers as it has CPUs; `MaxJobs` defaults to no more jobs than give each two CPUs; and `task shared:runner:status` shows the processors and the share. The runners take it when they next start from shared-tooling's own checkout (runner/README.md).

## [2.19.0] - 2026-11-20

### Added

- `task shared:ci:share` (`ci/Invoke-CiShare.ps1`) runs `task test`, or the command after `--`, with the CPUs a job on the self-hosted runners has: its share of them (the runners' `JobCpus`, or `CPUS=4`), given in `CI_CPUS`, `GOMAXPROCS` and `DOTNET_PROCESSOR_COUNT`, and the command held to that many processors. A test that passes only with a desk's spare CPUs fails there before it fails in CI; `standards/testing.md` asks for it of tests that wait or time something.
- `soon()` in `test/web/wait.js` waits for what a spec checks for up to `waitTimeout`, five seconds, exported from `test/web/vitest.js`, where `vi.waitFor` waits one second. A spec imports it by path, as `vite.config.ts` imports the preset.
- `@jwill89/lint-web` and `@jwill89/lint-web/react` refuse, in specs, a `vi.waitFor` or `vi.waitUntil` that names no timeout (`no-restricted-syntax`): wait with `soon()`, or pass one. A project whose specs set `no-restricted-syntax` themselves puts the shared entry first in theirs, from `specWaitRules`, a named export of both. `standards/testing.md` (Every stack, Vitest) has the rule.

### Changed

- `vitestDefaults` runs one worker for each CPU of `CI_CPUS` but one when it is set, so a CI job runs as many spec files at once as its share of the CPUs allows rather than one for every processor of the machine, and makes `waitTimeout` `expect.poll`'s default timeout in place of one second.

## [2.18.0] - 2026-11-17

### Added

- `task shared:web:audit` (`repo/Invoke-NpmAudit.ps1`) runs the npm audit `web.yml` runs, on a front end's folder (`DIR=web` by default), so a project's `task check` and CI pass over the same advisories. A project task that runs `npm audit --audit-level=high --omit=dev` itself swaps to it.

### Changed

- `web.yml`'s audit step honors the `osv-scanner.toml` beside the front end's lockfile, the file OSV-Scanner reads. It passes over each advisory an `[[IgnoredVulns]]` entry names by its GHSA id until the entry's `ignoreUntil`, printing each with its reason, and passes over with them each package npm flags only through those, such as `vue-router` through `picomatch`. Any other advisory of high severity or above in the packages that ship still fails it, and with no `osv-scanner.toml` it passes and fails as `npm audit --audit-level=high --omit=dev` did. `standards/packages.md` (Audits) says so.
- `repo/osv-scanner.example.toml` holds an entry for picomatch's ReDoS advisory (GHSA-fc5q-39xc-vjpf, through 4.0.7, no fixed release yet), which comes with Vite, Vitest, Stylelint, vue-tsc, ESLint's fast-glob and vue-router 5's build plugin. A project copies it beside each lockfile that has picomatch once it has checked its built app holds none of picomatch's code.

## [2.17.0] - 2026-11-17

### Added

- `changes.yml` runs only the CI jobs a change needs. A project's `ci.yml` names its areas in a `changes` job, and each job's `if:` reads whether its area changed (`fromJSON(needs.changes.outputs.areas).<area>`).
  - A push is compared with the newest commit of the branch whose CI passed, so a failed or canceled run's changes are checked by the next one; a pull request is compared with its base.
  - Every job runs when `.github/`, `shared`, the Taskfile, `.editorconfig` or `.gitattributes` change; when a changed file matches no area and isn't Markdown, the license or editor settings; and on any event other than a push or pull request.
  - `scripts` (PowerShell files) and `lockfiles` come with every repo.
  - A job that needs one that may be skipped, such as the release job, starts its `if:` with `!failure() && !cancelled()`.
  - `task shared:ci:changes` prints which jobs a push of the working tree would run.
- `report.yml` gives a failed run one report: every job's result, the step each failed job stopped at, and each failed check with the files and lines it names, the values of the variables its command used and its last lines of output. It heads the run's page and goes up as the `ci-report` artifact with each failed check's whole log. `task shared:ci:report` prints the branch's latest report, and `standards/docs-and-agents.md` has agents read it before a raw log. A project calls it last, `needs:` every other job, `if: failure()`.
- Every shared workflow runs its checks through `ci/Invoke-CiCheck.ps1`, so a failing check marks the lines it names on the commit and in a pull request's diff, and writes its failure to the job's summary. A project's own job can run its checks the same way (README, Adding it to a project).

### Changed

- `go.yml` and shared-tooling's own CI run golangci-lint with `go run` at the `golangci-lint-version` input, in place of `golangci/golangci-lint-action`: still built from source with the module's own Go, now through the report.
- `task shared:lint:scripts` and `pwsh.yml` print each PSScriptAnalyzer finding as one line, `path:line:col: severity rule: message`, which an editor's terminal links to the line, in place of a table.

## [2.16.1] - 2026-11-16

### Fixed

- `task shared:push` commits a Python update's `.in` file and the `.txt` compiled beside it as dependency files, where it stopped the push saying they changed while updating.

## [2.16.0] - 2026-11-16

### Fixed

- The deploy module's large transfers no longer crawl over the held connection: an upload or download of 1 MB or more (`Invoke-Upload`, `Send-File`, `Get-File`, and so `Copy-LiveDatabase`, `Copy-LiveFolder` and each `Sync-LiveFolder` batch) runs on an SSH connection of its own, about 8 MB/s where a channel of the shared one moved about 0.5 MB/s. A smaller one, and every remote command, still rides the held connection, and the module opens no more than four connections in any 30 seconds, waiting when it must, so `ufw limit ssh` never refuses one. `Get-File` reads the file's size and SHA-256 before the download rather than after.
- `Install-ServiceBinary -Database` takes its pre-deploy snapshot as the database file's own user, under umask 077, so the snapshot is that user's and 0600, as `Backup-RemoteDatabase` and the daily backups already were, where it was root's and 0644 without `-Umask 077`. Before anything stops it checks that user can write the snapshot's folder, and stops the deploy saying so when not: a project that keeps its snapshots in a folder only root can write gives that folder to the database's user first. The older root-owned snapshots age out over the next three deploys.

## [2.15.2] - 2026-11-16

### Added

- `task shared:deps:alerts` (`repo/Sync-DependabotAlerts.ps1`) holds Dependabot's alerts to the repo's `osv-scanner.toml` files: an open alert whose advisory one passes over, for the lockfile beside it, is dismissed as a tolerable risk with the entry's reason, and one it dismissed is opened again once the entry goes or its `ignoreUntil` passes. Dependabot's security update job then stops failing on an advisory with no fix in range. `-WhatIf` shows what it would do. `standards/packages.md` has the rule.

### Changed

- `task shared:push` runs `shared:deps:alerts` before it pushes; a failure there is a warning, and the push goes on.
- `task shared:web:specs -- --fix`, which `task shared:update` runs, writes a new `tsconfig.vitest.json` with the app config's `include` and `exclude` (the specs added where it misses them, and any pattern that would leave one out dropped) in place of `src/**` alone, so the specs' check sees the app's declaration files outside `src/` and leaves out what the app does, such as a service worker typed with a worker's globals.
- `typecheck-specs.mjs` (`web.yml`'s specs' check and `task shared:web:specs`) fails, naming the files, when `tsconfig.vitest.json` leaves out a declaration file the app's config takes in, in place of the type errors that followed.

### Fixed

- `task shared:changelog:links` and `shared:changelog:check` (and so `docs.yml`) take a version of four numbers, such as a Dalamud plugin's `## [4.0.0.0]`, which they passed over before, so its heading got no link and the check never saw it.

## [2.15.1] - 2026-11-15

### Fixed

- `runner/`: building the job image, at a start, at the six-hourly check or by hand, no longer removes the image a running scaler names, which left every job it was given queued. The scaler names `ci-runner:current`, which each build moves to the newest image, so new jobs take a rebuilt image at once; only a change to `scaler/` restarts the scaler.

## [2.15.0] - 2026-11-15

### Added

- `runner/`'s image has yq (mikefarah's, as on GitHub's image), which a project's release script may read YAML with.
- `runner/` keeps the jobs' download and build caches between jobs: every Linux job mounts the `ci-cache` volume at `/ci-cache`, where the image points Go's module and build caches, golangci-lint's, npm's and Composer's, and the Windows jobs keep theirs, golangci-lint's now among them, under `%USERPROFILE%\.ci-runner\windows`. `runners.psd1`'s `CacheSize` (30 GB) caps each; a start or the six-hourly check empties one grown past it.

### Changed

- On a self-hosted runner, `go.yml`, `osv.yml`, `web.yml`, `e2e.yml` and `php.yml` skip GitHub's cache for Go's caches, golangci-lint's, npm's download cache and Composer's `vendor`, which the runner keeps itself; `node_modules` still goes through it, for a run's later jobs. On GitHub's runners nothing changes. A project's own job takes `cache: ${{ runner.environment == 'github-hosted' }}` on `setup-go` and `skip-cache: ${{ runner.environment != 'github-hosted' }}` on golangci-lint's action (runner/README.md).

### Removed

- `codeql.yml`, and `standards/security.md`'s rule that a public repo runs CodeQL: the owner decided it isn't worth running, and no project calls the workflow.

## [2.14.0] - 2026-11-15

### Added

- `runner/` can give a repo's job containers the distro's Docker: list it in `runners.psd1`'s `DockerRepos`, and its jobs get the socket and a work folder under `/var/lib/ci-work` at the same path in the distro, so `docker run -v` on the job's own files works. The job image has Docker's command line and buildx.
- `runner/` can run a repo's Windows jobs on this machine: list it in `WindowsRepos`, and a second scaler, built for Windows from `runner/scaler/` with this machine's Go, serves the scale set `<Name>-windows`, running each job from a fresh copy of the runner's Windows release as a process, as you, up to `WindowsMaxJobs` (1) at once. A job goes there with `runs-on: ${{ !github.event.pull_request.head.repo.fork && vars.CI_RUNNER && format('{0}-windows', vars.CI_RUNNER) || 'windows-2025' }}`. `task shared:runner:stop` ends its runners, and `shared:runner:status` shows them.

## [2.13.0] - 2026-11-15

### Added

- `task shared:runner:start`, `shared:runner:stop` and `shared:runner:status`, in every repo, start, stop and show this machine's self-hosted runners through `runner/Invoke-CiRunner.ps1`, which works through the module the runners were installed from. Start waits until the scaler takes jobs; stop also shuts the runners' WSL distro down, so WSL can give its memory back. They replace shared-tooling's own `task runner:start`, `runner:stop` and `runner:status`.

### Changed

- `osv.yml` runs `repo/Invoke-VulnerabilityScan.ps1`, the scan `task shared:vuln` runs, in place of Google's OSV-Scanner workflow, so CI scans with the same OSV-Scanner release as a local check and runs on the calling repo's `CI_RUNNER` like the other workflows. It takes a `shared-path` input (`shared` by default), no longer needs the `actions: read` and `security-events: write` permissions a call gave it, and ignores `upload-sarif`: nothing goes to code scanning.
- `runner/`'s image has the GitHub CLI, which the projects' release jobs call.
- `runner/` starts each job's container when GitHub assigns the job, through a scaler on GitHub's runner scale set client (`runner/scaler/`), in place of a ready runner per slot. A run's jobs go side by side, up to `MaxJobs` across all the repos, and nothing but the scaler runs between jobs. Every job's container runs in the `ci.slice` systemd slice, whose `Cpus` and `Memory` cap what the running jobs share. In `runners.psd1`, `Repos` is a list of names; `Name` (`wsl` by default) names each repo's scale set and is the label `CI_RUNNER` takes in place of `self-hosted`; `Memory` is all the jobs' memory and `JobMemory` one job's; `Labels` and `NamePrefix` are gone. By default the jobs share half the distro's CPUs and three quarters of its memory, and `MaxJobs` is as many jobs as that memory holds at 1.5 GB each. The runners no longer start at sign-in: the "CI runners" task runs only when `task shared:runner:start` starts it (run `task runner:install` again to drop the old trigger).
- `task shared:push` no longer runs the OSV scan and `task check` before pushing, which CI runs a minute later on the same machine. It takes the in-range updates as before and commits them without a check, starts the self-hosted runners when the repo's `CI_RUNNER` variable names them, pushes, then follows the commit's CI runs, printing each job as it ends, and fails with the failed steps' log when a run fails. `-SkipCheck` is gone; `-NoWait` pushes without following CI, and `-WaitMinutes` (30) bounds the wait.
- Every shared workflow sends a pull request from a fork to GitHub's `ubuntu-24.04`, whatever the repo's `CI_RUNNER` names, so a public repo can use the self-hosted runners once it requires approval for outside contributors' runs (runner/README.md).

## [2.12.0] - 2026-11-15

### Added

- `runner/`: self-hosted Actions runners for a Windows machine. `Install-CiRunner` (in `CiRunner.psm1`) sets up a WSL distro of their own with Docker, which can't reach the Windows drives, and a sign-in task; `Start-CiRunner` keeps a ready runner for each private repo listed in `%USERPROFILE%\.ci-runner\runners.psd1`, each job in a fresh container from the `Dockerfile`'s image; `Stop-CiRunner` and `Get-CiRunnerStatus` stop and show them. `task runner:install`, `runner:start`, `runner:stop` and `runner:status` run them from this repo.

### Changed

- Every shared workflow but `osv.yml` runs its job on `runs-on: ${{ vars.CI_RUNNER || 'ubuntu-24.04' }}`: on the runner the calling repo's `CI_RUNNER` variable names, and on GitHub's `ubuntu-24.04` as before while the variable is unset.

## [2.11.0] - 2026-11-14

### Added

- `Sync-LiveFolder` keeps a copy on the dev machine of a host-only folder too large to archive on the host: only new and changed files are fetched, each checked against the host's SHA-256, nothing is written on the host, and no local file is deleted without `-Delete`.
- `Install-BackupTimer -Exclude` leaves files and folders out of a folder's daily archive, by name or by path from the folder's top.
- `Expand-DeployTemplate` fills a cron file, unit or vhost template with the deploy's values for `Compress-DeployArchive`, and stops the deploy while a placeholder is left unfilled.
- `Get-ServiceMemory` reports a service's memory on the host, now and at its peak since it started, with its cap and twice the peak; it changes nothing.
- `task shared:docs:check` runs everything `docs.yml` checks, with `CHANGELOGS=` for a second CHANGELOG, for a project's `task check`.
- `task shared:web:specs -- --fix` writes a front end's `tsconfig.vitest.json`, or adds the shared base to its `extends`.
- `@jwill89/lint-web/js` exports `tseslint`, for a plain-JavaScript site under `checkJs` that adds typescript-eslint's type-checked rules.
- The shared `.editorconfig` indents Python by four spaces.
- `README.md`: a `check` task to start from, covering the coverage floors, the specs' type-check, the generated files and `shared:docs:check`.
- `standards/README.md`: one line each of a departure, a gap and a gap waiting on the owner, and how an older "Where this project departs" section splits into the two lists, with Since dates.
- `standards/docs-and-agents.md`: a worked example of an app and a plugin with a CHANGELOG and tag prefix each, and a `Rollout complete, YYYY-MM-DD.` line that closes a finished rollout plan.
- `standards/deploy-and-ops.md`: what makes a folder host-only, the size `docs/ops.md` names above which a folder is copied to the dev machine instead of archived on the host, and `MemoryMax=` set at about twice the service's measured peak, recorded with the date.
- `standards/deploy-and-ops.md`: a static, PHP or Grav site with nothing on the host to back up may write one "Backups and restore" section in `docs/ops.md` in place of three, from a template.

### Changed

- `task shared:repo:check` and `docs.yml` fail unless `CLAUDE.md` is exactly the standard form and `AGENTS.md` exists; `task shared:repo:sync` writes a missing `CLAUDE.md`.
- `task shared:update` writes each front end's missing `tsconfig.vitest.json`, adds the shared base to one that lacks it, and names what it leaves to fix by hand.
- `task shared:changelog:links` names each version that was never tagged, to be tagged or have its heading dropped.
- `task shared:version:check` reads the release from the shared-tooling copy its tasks run from, wherever the submodule sits.
- `standards/README.md` and `standards/docs-and-agents.md`: a departure waiting on the owner's decision has no reason yet and is listed as not yet meeting the standards; departures go under "Departures from the standards".
- `standards/docs-and-agents.md`: `PLAN.md` is kept only by an app with product decisions, and `docs/decisions.md` only once there is a dated line to write; a plugin or a static site may have neither.
- `standards/deploy-and-ops.md`: in a public repo the app's port lives only in the deploy config, and `docs/ops.md` names the `AppPort` setting; `www-data` and the distro's other accounts may be written out, and so may local development ports.
- `standards/code-style.md` and `standards/api-and-realtime.md`: a 4xx response is logged at info, never as an error, and without a stack trace.
- `standards/packages.md` and `standards/testing.md`: Python scripts in a project that isn't a Python project get Dependabot and OSV-Scanner over their requirements, and no ruff, mypy or pytest.
- `standards/testing.md` and `@jwill89/lint-web/tsconfig.vitest.json`: how an app with one `tsconfig.json` and its specs beside the code takes the specs' config.
- `lint/web/README.md`: a static site's install, and the type-checked rules a `checkJs` site may add.

### Fixed

- `task shared:changelog:links` linked the version above one that was never tagged to a compare that found nothing; it now links that version to its own tag page.

## [2.10.2] - 2026-11-14

### Added

- `codeql.yml` analyzes Python, and Go, which CodeQL builds: `go-version-file` sets up the module's Go, and `download-artifact` with `download-path` brings in the front end's build for a binary that embeds it.

### Changed

- `standards/security.md`: a public repo's CodeQL run covers its Python and Go too; a private repo runs none, since it would need GitHub's paid Code Security.

## [2.10.1] - 2026-11-14

### Fixed

- `python.yml`, `e2e.yml`: uv's setup action is pinned to `astral-sh/setup-uv@v10.3.3`. That action publishes no major-version tag, so `@v10` resolved to nothing and every Python run stopped before its first step.

## [2.10.0] - 2026-11-14

### Added

- `lint/python/ruff.toml`: the shared ruff rules and formatter settings a Python project's `pyproject.toml` extends.
- `python.yml`: uv at a pinned version, the Python `.python-version` names, the hashed dev requirements, ruff, ruff format, `mypy --strict`, and pytest held to the coverage floor in `pyproject.toml`, with a step before the checks that can be cached and an artifact uploaded after them.
- `e2e.yml`: `python-version-file`, `python-requirements` and `uv-version`, to start a Python server, and `download-artifact` with `download-path`.
- `task shared:python:setup`, `shared:python:lint` and `shared:python:test`, which run what `python.yml` runs.
- `test/python/coverage_floor.py`: a Python run fails when `pyproject.toml` sets no coverage floor or package.
- `task shared:deps` and `shared:deps:update` take Python's compiled requirements: the direct packages against PyPI, floors raised and the files compiled again by the command in their headers.
- `Install-PythonEnvironment` builds a Python service's environment on the host before its folder swaps in, reusing one already built for the same Python and requirements.
- `Switch-RemoteDirectory` and `Restore-RemoteDirectory` take `-OnRestore`, and `-ServiceName` to name the vhost after a service shipped as a folder.
- `Install-HostConfig -HealthUrl`, with `-EnvFile`, `-HealthDefault` and `-HealthTimeoutSeconds` (60 by default), waits for a code-run service's `/healthz` after its restart.
- `deploy/pwsh/README.md`: the shape of a Python web service's deploy.
- Python in the standards: `code-style.md`, `testing.md` and `packages.md` gain Python sections, `api-and-realtime.md` gives a Python service `/api/v1` and a spec generated from its pydantic models, and `deploy-and-ops.md` covers its environment, its health check and its gunicorn unit.

### Changed

- `repo/dependabot.example.yml`: Python's compiled requirements go under the `uv` ecosystem, whose updates keep `--universal` and `--python-version`, with an example hold for a package whose data must match its minor.
- `task shared:vuln` scans every `requirements*.txt`, `requirements-dev.txt` included.
- `standards/deploy-and-ops.md`: every restart in a rollback clears systemd's start limit first.

## [2.9.0] - 2026-11-13

### Added

- `standards/naming.md`: a project's repo is named for its type and then the project, such as `discord-bot-quizbot` or `site-harbor-books`.
- `standards/README.md`: an `AGENTS.md` keeps a "Not yet meeting the standards" list, each item saying what falls short of which rule and since when. A departure counts only when it states its reason, and a project meets the standards once that list is empty and holds every gap.
- `standards/deploy-and-ops.md`: one list of what `docs/ops.md` holds: host setup (a script, or the commands a static or PHP site on the shared host needs), backups, restore steps, the restore drill and the date it last ran, production-only checks, `Upgrading to x.y.z`, rolling back and logs.
- `codeql.yml`: CodeQL for a public repo, over its JavaScript and TypeScript, C# and workflows.
- `task shared:changelog:links` writes the compare link of every CHANGELOG heading, and `task shared:changelog:check` checks them as `docs.yml` does.
- `task shared:go:coverage` runs a Go module's tests and holds the coverage floor `go.yml` holds, and `task shared:web:specs` type-checks a front end's Vitest specs as `web.yml` does.
- `@jwill89/lint-web/js`: ESLint for plain JavaScript, for a static site with no framework or TypeScript.
- `@jwill89/lint-web/tsconfig.vitest.json`: the base a front end's `tsconfig.vitest.json` extends, adding Node's types and taking in the specs.
- `web.yml`: `php-version` and `php-extensions`, for a script that runs PHP.
- `Install-BackupTimer -Folder` backs up a folder, such as a site's uploads, as a daily compressed archive, and `Copy-LiveFolder` pulls a fresh archive of it to the dev machine.
- `Install-HostConfig` installs a site's cron file and the units of a worker that isn't a binary, restarts the workers and puts everything back if they don't stay up; `Restore-HostConfig` puts them back after a failed smoke check.
- `Invoke-SmokeCheck -SiteUrl` with `-Version` checks the version `/healthz` reports, and with `-EntryScript` the entry script `/` names.
- `deploy/pwsh/README.md`: a project may add a deploy setting beyond the shared names once its `AGENTS.md` names it, and the vhost template shows HSTS and the Cloudflare visitor-address lines.

### Changed

- `web.yml` fails an app with Vitest specs unless its `tsconfig.vitest.json` extends `@jwill89/lint-web/tsconfig.vitest.json` and takes in every spec, then type-checks the specs with it.
- `docs.yml` fails when a CHANGELOG heading has no compare link; its `changelogs` input names a second part's CHANGELOG.
- `Invoke-SmokeCheck` sends every request with a fresh `?deploy=` token, so no cached copy can pass; a check with `CacheBust = $false` goes out as written.
- `standards/deploy-and-ops.md`: in a public repo the certificate name, server paths, service users, ports and admin addresses are placeholders everywhere, docs, cron files and `.env.example` included, while public hostnames may stay. `-Preview` is optional, `/healthz` is required only of an app run as a systemd service, each project's `docs/ops.md` records its port, a project already live owes one restore drill on the host, and a folder only the host holds is backed up daily.
- `standards/security.md` and `standards/deploy-and-ops.md`: HSTS and the Cloudflare visitor-address lines go in each site's own vhost, and a public repo calls the shared `codeql.yml`.
- `standards/testing.md`: a React app's specs use `test/web`'s preset too, and `task check` holds every coverage floor CI holds.
- `standards/docs-and-agents.md`: `task check` runs every coverage floor and generated-file check CI runs, compare links are written by tooling, and a repo with two parts versioned apart keeps one CHANGELOG per part, each tagged with its own prefix.
- `standards/naming.md`: app-wide front-end pieces may sit in `src/app/`.
- `standards/performance.md`: served images may be AVIF as well as WebP.

### Removed

- `lint/go/go.exe`, a 4 MB Windows build shipped by mistake since 2.7.1.

### Fixed

- `@jwill89/lint-web/prettier` had no type declarations, so a `prettier.config.ts` importing it had no types.
- `test/e2e`'s `playwrightDefaults` looked for `@playwright/test`'s types outside the front end's own install, so a Playwright config could check against another copy or none.

## [2.8.0] - 2026-11-11

### Added

- `deploy/pwsh/README.md`: one name for each deploy setting every project reads (`CertName`, `WebRoot`, `AppPort`, `ServiceUser`, `ServerName` and `ServerAlias`, and the rest), and what is deliberately not a setting.
- `Switch-RemoteDirectory` and `Switch-RemoteItemSet` ship a site's vhost (`-Vhost`, `-ServerName`) as `Install-ServiceBinary` does, and `Restore-RemoteDirectory` and `Restore-RemoteItemSet` put it back (`-ServerName`).

### Changed

- A site's vhost is one file holding both ports, `/etc/apache2/sites-available/<name>.conf`, named after the service or, for a site served from a folder, its `ServerName`. `Install-ServiceBinary -VhostPath` is optional and defaults to that name, and `VhostPath` is not a deploy setting.
- A deploy that ships a vhost disables every other enabled site serving its names, such as certbot's `-le-ssl` file, in the same configtest and reload, and a rollback enables them again. It refuses, changing nothing, when one of those sites serves another name or the new file drops a port. When nothing else serves the names, Apache is left as it was.
- `Restore-ServiceBinary` puts back a vhost the last deploy changed without being given `-VhostPath`.
- `standards/deploy-and-ops.md`: one vhost file per site, shipped by the deploy and never edited by certbot, and what to do if certbot writes a `-le-ssl` file beside it.

## [2.7.1] - 2026-11-10

### Changed

- `standards/packages.md`: a Go module's version is the `go` line of `go.mod`, the release it requires, raised when a Go security release lands; no separate `toolchain` line.
- `lint/go` requires Go 1.27.4, which fixes a crash in Go's HTTP server (GO-2026-6859).

## [2.7.0] - 2026-11-10

### Added

- `standards/docs-and-agents.md`: what a changelog entry says. A CHANGELOG lists changes a user could notice, a sentence or two each; it is project-agnostic like a comment, gives no instructions, leaves out internal work, and released entries are held to the same rules.
- `standards/security.md`: in Go, a path from a request is checked with `path`, never `path/filepath`.
- `standards/api-and-realtime.md`: signing in and out, sign-up and every other credential ceremony are API operations under `auth/`, in the spec. An operation a browser navigates to, such as an OAuth start or callback, answers 302 with `Location` whatever happens, a 401 from a sign-in operation stays with its page, and with huma a sign-in operation reaches the session through its context.

### Changed

- `standards/deploy-and-ops.md`: a release's steps beyond the deploy go in the project's `docs/ops.md` under `Upgrading to x.y.z`; the CHANGELOG entry only points there.
- `standards/deploy-and-ops.md`: every deploy ships the service's units and its vhost from templates in the repo, with host-specific values filled from the git-ignored deploy config, and nobody edits them on the host.
- `standards/api-and-realtime.md`: a Go service's API sits under `/api/v1`; a PHP site's stays under `/api`.
- `Install-BackupTimer`'s service unit and shared job differ in their comments only, so each project's next deploy installs them again and runs the backup once to check them.

### Removed

- `PLAN.md` and `plans/`: shared-tooling holds no project's plan. A project's link to either no longer resolves.

### Fixed

- A deploy whose remote run was long, over about 16 KB of script, failed with `FATAL ERROR: Error 109: The pipe has been ended` and "The deploy failed on the host", though the host ran none of it. Such runs now go through; a script over 128 KB is refused before anything is sent, and a step that never reached the host says none of it ran.

## [2.6.0] - 2026-11-10

### Added

- `go.yml`: a `coverpkg` input, passed to `go test -coverpkg`. With `./...`, code is credited with the tests of every package that runs it, not only its own package's; empty, the default, keeps each package's own.

## [2.5.0] - 2026-11-10

### Added

- `standards/comments.md`: what a comment is for, and each language's doc-comment convention. A comment describes the code as it is, gives its reason itself rather than pointing elsewhere, and keeps history out; the same holds for text that becomes documentation, such as OpenAPI descriptions. The comment rules in `code-style.md` move there.

## [2.4.0] - 2026-11-09

### Added

- `task deploy` ships the newest release CI tagged on main, built in a checkout of its own with clean installs from its lockfiles (`Get-DeployRelease`, `New-ReleaseTree`, `Remove-ReleaseTree`). Commits after a release no longer stop a deploy with "HEAD is not tagged", and nothing uncommitted reaches it.
- `Get-DeployedRelease` and `Set-DeployedRelease`: the host records the release each deploy left running, once it passes its checks, and a deploy of the release already running does nothing unless run with `-Force`.

### Fixed

- `task shared:deps` and `task shared:push` listed a NuGet package an SDK adds by itself as a major update, though Dependabot never opens it.
- `task shared:lint:scripts` crashed on every try on a large PowerShell module.

## [2.3.2] - 2026-11-09

### Fixed

- `test/web`'s `vitestDefaults`: a test file's first test could time out under `task check`'s load and fail a check that passed on its own. Each test now gets 15 seconds instead of Vitest's 5.

## [2.3.1] - 2026-11-09

### Fixed

- `task shared:deps:update` and `task shared:push` failed with `ETARGET` ("No matching version found") on an npm release made that day.

## [2.3.0] - 2026-11-08

### Changed

- `standards/testing.md`: a task that two of `check`'s parallel steps depend on and that writes files runs once (`run: once`). An end-to-end suite that starts its own server stops with a message when its port is taken, fails setup when its server doesn't come up, and keeps the server's output in a log file.

### Fixed

- `task shared:deps` and `task shared:push` missed the minor and patch updates of an exactly pinned npm package or a `~` range, which Dependabot then opened as a pull request.

## [2.2.3] - 2026-11-07

### Changed

- `standards/testing.md`: `task check` starts its independent steps at once (`task --parallel --output prefixed`), then runs the build, the end-to-end suite and any generated-code diff in order.

## [2.2.2] - 2026-11-07

### Fixed

- `task shared:deps:update` raised only some packages of a family that pin each other, leaving two copies of one and a failing type check.

## [2.2.1] - 2026-11-07

### Fixed

- `task shared:deps` offered Composer updates that the project's own `conflict` rules or a held package keep back, and named them in the commit though they were never taken.
- `task shared:push` put every change in the working tree into its `chore(deps)` commit. It commits only manifests and lockfiles, and stops if anything else changed.

## [2.2.0] - 2026-11-07

### Added

- `task shared:push`, for a project's `task push`: on a clean tree, it lists the in-range updates Dependabot would open, takes them once you agree as one `chore(deps)` commit, scans for advisories, runs `task check` and pushes. Majors are listed for Dependabot to open one by one.
- `task shared:deps` and `task shared:deps:update`: the updates Dependabot would open for npm, Go, Composer, NuGet and GitHub Actions; `deps:update` takes the in-range ones.
- `task shared:vuln`: OSV-Scanner over every lockfile the repo tracks, as CI's OSV job scans them, honoring each `osv-scanner.toml`.
- `repo/osv-scanner.example.toml`: the advisories in lint, test and build tooling that OSV-Scanner may pass over, for a project to copy beside a lockfile. `standards/packages.md` says when an advisory may be passed over.

### Fixed

- `task shared:lint:scripts` could report a finding that wasn't there after PSScriptAnalyzer crashed and was retried.

## [2.1.7] - 2026-11-07

### Changed

- `standards/deploy-and-ops.md`: `task deploy` deploys everything a project has, in order: the backend, the front end, then a Dalamud plugin, published only when its version is new. Parts that ship separately deploy alone as `deploy:backend`, `deploy:frontend` and `deploy:plugin`; there is no `deploy:both` or `deploy:all`.

## [2.1.6] - 2026-11-07

### Changed

- `standards/components.md`: every icon is a `<font-awesome-icon>`, never an `<i class="fa-…">` element, a kit script or `dom.watch()`, and an app's one icon register is checked by a test.
- `standards/packages.md`: a Font Awesome kit holds only the styles its sites import from, since every style adds to each download, and several sites may share one kit.

## [2.1.5] - 2026-11-07

### Fixed

- `web.yml` and `e2e.yml` downloaded every Font Awesome package again whenever the lockfile changed, and kept nothing from a job that failed after installing. A package is downloaded again only when its own version changes.

## [2.1.4] - 2026-11-07

### Changed

- The Font Awesome secret is named `FONTAWESOME_NPM_TOKEN` in every repo's Actions and Dependabot secrets; `web.yml` and `e2e.yml` take it as their `FONTAWESOME_TOKEN` input.

## [2.1.3] - 2026-11-07

### Changed

- `standards/performance.md` and `components.md`: a service worker never caches an API answer or anything per viewer, may cache content-hashed files and thumbnails, and precaches the app shell only in an installable app.
- `standards/packages.md`: Font Awesome comes from the free packages where they cover a site's icons, otherwise from the site's own Pro kit package.

## [2.1.2] - 2026-11-07

### Changed

- `lint/web`'s README covers a template-only component, on which `tsStylistic`'s type-aware rules fail to load.
- `standards/README.md`'s `CLAUDE.md` example passes markdownlint.

## [2.1.1] - 2026-11-07

### Fixed

- `standards/accessibility.md` named WCAG 2.2 AA as the target. The target is AAA, with AA as the floor where AAA can't be met; axe in `test/a11y` still enforces AA.

## [2.1.0] - 2026-11-07

### Added

- `standards/`: the rules every project follows, in 13 files by area with `standards/README.md` as the index, each rule marked with how it is checked. A project's `CLAUDE.md` imports `@shared/standards/README.md`. Where a current, accepted RFC covers something, the projects follow it, so timestamps are stored as RFC 3339 text in UTC.

### Changed

- `repo/dependabot.example.yml` skips vue-tsc 3.3.14, which reports false errors in a template with `//` in a static attribute.
- `repo/dependabot.example.yml` gives the Font Awesome registry no `scope:`, with which Dependabot's npm pull requests failed `npm ci`.

## [2.0.0] - 2026-11-06

A major: a project's own Stylelint moves to 18.

### Added

- `LICENSE`: the MIT license, for this repo only.
- `Backup-RemoteDatabase`: the compressed, checked snapshot a site that isn't a service takes before its migrations, with the command that puts it back ready for the step's failure message.
- `Copy-LiveDatabase -Owner`: the host's copy is made as the database's user.

### Changed

- **Breaking:** `lint/web` moves to Stylelint 18, with `stylelint-config-standard` 41 and `stylelint-config-recommended` 19, five more recommended rules, and Node ^24.15.0 or >=26. `stylelint-config-recommended-scss` has no release for it.
- `task shared:update` raises a project's own copy of a `lint/web` or `test/a11y` peer that falls outside the release's range before it reinstalls, since npm refuses the new package beside the old tool.
- `Install-ServiceBinary -Database` names its snapshots by the time in UTC, not the deploying machine's local time.
- `repo/dependabot.example.yml` ignores the majors of ESLint, Prettier, Stylelint and their plugins and configs, which move in `lint/web` first.

## [1.3.0] - 2026-11-06

### Changed

- The README adds an end-to-end suite's `test-results/**` to a project's markdownlint ignores, since a failed run leaves Markdown there.
- `deploy/pwsh`: every database backup kept on the host is compressed with gzip and checked (`PRAGMA integrity_check`, then `gzip -t`) before it takes its place, and every restore decompresses. Each project's next deploy runs the changed backup job once, which compresses the existing daily copies.

### Fixed

- `task shared:lint:scripts` failed on a tracked script deleted in the working tree and not yet committed.

## [1.2.0] - 2026-11-06

### Added

- `Install-BackupTimer`: a project's daily database backup as a systemd timer, installed and checked by its deploy and keeping 28 days; `-Command` runs the project's own backup instead.
- `e2e.yml`: the reusable end-to-end job, running the caller's Playwright suite in the runner's Chrome, with Go or PHP when asked, and keeping the traces of a failed run.

### Fixed

- Node could read `test/e2e/playwright.js` as CommonJS.

## [1.1.2] - 2026-11-06

### Fixed

- Every Vite build that imported `test/web/vitest.js` warned that a future Vite would refuse it as CommonJS.

## [1.1.1] - 2026-11-05

### Fixed

- `go.yml`'s govulncheck panicked (`unexpected expr: *ast.KeyValueExpr`) under Go 1.27.

## [1.1.0] - 2026-11-05

### Added

- `lint/web`'s `tsconfig.app.json` turns on `noUncheckedIndexedAccess`, so an index into an array or a record may find nothing, which raises type errors where code assumes it can't.

### Fixed

- `dotnet.yml`'s tests failed for a test project on Microsoft.Testing.Platform.
- `lint/web`'s README covers the older plugin copy a lockfile can keep nested, which makes ESLint warn.

## [1.0.1] - 2026-11-05

### Fixed

- `task shared:lint:scripts` failed CI when PSScriptAnalyzer crashed several times in a row on a cold start.

## [1.0.0] - 2026-11-05

### Added

- `lint/web`: `@jwill89/lint-web`, replacing the `jwill89/eslint-config` submodule: ESLint for Vue 3 and TypeScript with template accessibility, a React variant with JSX accessibility, Prettier, Stylelint and base tsconfigs.
- `lint/go`: the golangci-lint template, and `golangci-sync`, which writes each module's `.golangci.yml`.
- `lint/php`: the PHPStan base (level 8), the PHP CS Fixer rules (PER-CS 3.0) and the Rector set.
- `lint/dotnet`: the .NET analyzers and the C# code style, checked in the build.
- `lint/pwsh`: the PSScriptAnalyzer settings and the script that runs them.
- `lint/markdown`: the markdownlint config.
- `deploy/pwsh`: `SharedDeploy`, the deploy module: one archive and one shared SSH connection per deploy, smoke checks with rollback, plugin publishing and the live database pull.
- `test/`: the Vitest settings, axe checks for Playwright, the Playwright settings, and coverage floors for Go and PHP.
- `repo/`: the shared `.editorconfig` and `.gitattributes`, the Taskfile include, the Dependabot example, and `task shared:update` with its version check.
- `.github/workflows`: reusable workflows for each stack (`web`, `go`, `php`, `dotnet`, `pwsh`, `docs`, `osv`).

[Unreleased]: https://github.com/jwill89/shared-tooling/compare/v4.13.1...HEAD
[4.13.1]: https://github.com/jwill89/shared-tooling/compare/v4.13.0...v4.13.1
[4.13.0]: https://github.com/jwill89/shared-tooling/compare/v4.12.1...v4.13.0
[4.12.1]: https://github.com/jwill89/shared-tooling/compare/v4.12.0...v4.12.1
[4.12.0]: https://github.com/jwill89/shared-tooling/compare/v4.11.2...v4.12.0
[4.11.2]: https://github.com/jwill89/shared-tooling/compare/v4.11.1...v4.11.2
[4.11.1]: https://github.com/jwill89/shared-tooling/compare/v4.11.0...v4.11.1
[4.11.0]: https://github.com/jwill89/shared-tooling/compare/v4.10.2...v4.11.0
[4.10.2]: https://github.com/jwill89/shared-tooling/compare/v4.10.1...v4.10.2
[4.10.1]: https://github.com/jwill89/shared-tooling/compare/v4.10.0...v4.10.1
[4.10.0]: https://github.com/jwill89/shared-tooling/compare/v4.9.0...v4.10.0
[4.9.0]: https://github.com/jwill89/shared-tooling/compare/v4.8.0...v4.9.0
[4.8.0]: https://github.com/jwill89/shared-tooling/compare/v4.7.0...v4.8.0
[4.7.0]: https://github.com/jwill89/shared-tooling/compare/v4.6.0...v4.7.0
[4.6.0]: https://github.com/jwill89/shared-tooling/compare/v4.5.0...v4.6.0
[4.5.0]: https://github.com/jwill89/shared-tooling/compare/v4.4.0...v4.5.0
[4.4.0]: https://github.com/jwill89/shared-tooling/compare/v4.3.1...v4.4.0
[4.3.1]: https://github.com/jwill89/shared-tooling/compare/v4.3.0...v4.3.1
[4.3.0]: https://github.com/jwill89/shared-tooling/compare/v4.2.0...v4.3.0
[4.2.0]: https://github.com/jwill89/shared-tooling/compare/v4.1.0...v4.2.0
[4.1.0]: https://github.com/jwill89/shared-tooling/compare/v4.0.1...v4.1.0
[4.0.1]: https://github.com/jwill89/shared-tooling/compare/v4.0.0...v4.0.1
[4.0.0]: https://github.com/jwill89/shared-tooling/compare/v3.0.3...v4.0.0
[3.0.3]: https://github.com/jwill89/shared-tooling/compare/v3.0.2...v3.0.3
[3.0.2]: https://github.com/jwill89/shared-tooling/compare/v3.0.1...v3.0.2
[3.0.1]: https://github.com/jwill89/shared-tooling/compare/v3.0.0...v3.0.1
[3.0.0]: https://github.com/jwill89/shared-tooling/compare/v2.19.7...v3.0.0
[2.19.7]: https://github.com/jwill89/shared-tooling/compare/v2.19.6...v2.19.7
[2.19.6]: https://github.com/jwill89/shared-tooling/compare/v2.19.5...v2.19.6
[2.19.5]: https://github.com/jwill89/shared-tooling/compare/v2.19.4...v2.19.5
[2.19.4]: https://github.com/jwill89/shared-tooling/compare/v2.19.3...v2.19.4
[2.19.3]: https://github.com/jwill89/shared-tooling/compare/v2.19.2...v2.19.3
[2.19.2]: https://github.com/jwill89/shared-tooling/compare/v2.19.1...v2.19.2
[2.19.1]: https://github.com/jwill89/shared-tooling/compare/v2.19.0...v2.19.1
[2.19.0]: https://github.com/jwill89/shared-tooling/compare/v2.18.0...v2.19.0
[2.18.0]: https://github.com/jwill89/shared-tooling/compare/v2.17.0...v2.18.0
[2.17.0]: https://github.com/jwill89/shared-tooling/compare/v2.16.1...v2.17.0
[2.16.1]: https://github.com/jwill89/shared-tooling/compare/v2.16.0...v2.16.1
[2.16.0]: https://github.com/jwill89/shared-tooling/compare/v2.15.2...v2.16.0
[2.15.2]: https://github.com/jwill89/shared-tooling/compare/v2.15.1...v2.15.2
[2.15.1]: https://github.com/jwill89/shared-tooling/compare/v2.15.0...v2.15.1
[2.15.0]: https://github.com/jwill89/shared-tooling/compare/v2.14.0...v2.15.0
[2.14.0]: https://github.com/jwill89/shared-tooling/compare/v2.13.0...v2.14.0
[2.13.0]: https://github.com/jwill89/shared-tooling/compare/v2.12.0...v2.13.0
[2.12.0]: https://github.com/jwill89/shared-tooling/compare/v2.11.0...v2.12.0
[2.11.0]: https://github.com/jwill89/shared-tooling/compare/v2.10.2...v2.11.0
[2.10.2]: https://github.com/jwill89/shared-tooling/compare/v2.10.1...v2.10.2
[2.10.1]: https://github.com/jwill89/shared-tooling/compare/v2.10.0...v2.10.1
[2.10.0]: https://github.com/jwill89/shared-tooling/compare/v2.9.0...v2.10.0
[2.9.0]: https://github.com/jwill89/shared-tooling/compare/v2.8.0...v2.9.0
[2.8.0]: https://github.com/jwill89/shared-tooling/compare/v2.7.1...v2.8.0
[2.7.1]: https://github.com/jwill89/shared-tooling/compare/v2.7.0...v2.7.1
[2.7.0]: https://github.com/jwill89/shared-tooling/compare/v2.6.0...v2.7.0
[2.6.0]: https://github.com/jwill89/shared-tooling/compare/v2.5.0...v2.6.0
[2.5.0]: https://github.com/jwill89/shared-tooling/compare/v2.4.0...v2.5.0
[2.4.0]: https://github.com/jwill89/shared-tooling/compare/v2.3.2...v2.4.0
[2.3.2]: https://github.com/jwill89/shared-tooling/compare/v2.3.1...v2.3.2
[2.3.1]: https://github.com/jwill89/shared-tooling/compare/v2.3.0...v2.3.1
[2.3.0]: https://github.com/jwill89/shared-tooling/compare/v2.2.3...v2.3.0
[2.2.3]: https://github.com/jwill89/shared-tooling/compare/v2.2.2...v2.2.3
[2.2.2]: https://github.com/jwill89/shared-tooling/compare/v2.2.1...v2.2.2
[2.2.1]: https://github.com/jwill89/shared-tooling/compare/v2.2.0...v2.2.1
[2.2.0]: https://github.com/jwill89/shared-tooling/compare/v2.1.7...v2.2.0
[2.1.7]: https://github.com/jwill89/shared-tooling/compare/v2.1.6...v2.1.7
[2.1.6]: https://github.com/jwill89/shared-tooling/compare/v2.1.5...v2.1.6
[2.1.5]: https://github.com/jwill89/shared-tooling/compare/v2.1.4...v2.1.5
[2.1.4]: https://github.com/jwill89/shared-tooling/compare/v2.1.3...v2.1.4
[2.1.3]: https://github.com/jwill89/shared-tooling/compare/v2.1.2...v2.1.3
[2.1.2]: https://github.com/jwill89/shared-tooling/compare/v2.1.1...v2.1.2
[2.1.1]: https://github.com/jwill89/shared-tooling/compare/v2.1.0...v2.1.1
[2.1.0]: https://github.com/jwill89/shared-tooling/compare/v2.0.0...v2.1.0
[2.0.0]: https://github.com/jwill89/shared-tooling/compare/v1.3.0...v2.0.0
[1.3.0]: https://github.com/jwill89/shared-tooling/compare/v1.2.0...v1.3.0
[1.2.0]: https://github.com/jwill89/shared-tooling/compare/v1.1.2...v1.2.0
[1.1.2]: https://github.com/jwill89/shared-tooling/compare/v1.1.1...v1.1.2
[1.1.1]: https://github.com/jwill89/shared-tooling/compare/v1.1.0...v1.1.1
[1.1.0]: https://github.com/jwill89/shared-tooling/compare/v1.0.1...v1.1.0
[1.0.1]: https://github.com/jwill89/shared-tooling/compare/v1.0.0...v1.0.1
[1.0.0]: https://github.com/jwill89/shared-tooling/releases/tag/v1.0.0
