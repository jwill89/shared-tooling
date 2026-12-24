# AGENTS.md

The guide to changing shared-tooling, for agents and developers alike. Read it before any change. The rules every repo follows, this one included, are in [standards/README.md](standards/README.md); [README.md](README.md) says what each folder holds and how a project takes a release, and isn't repeated here.

## What this repo is

The lint, test, CI and deploy pieces a set of projects share, held by each as a submodule at `shared/`, and the standards they follow. Its users are those projects: a task, a workflow input or a module function is what they touch, so a change is weighed by what a project must do to take it. This repo is itself the shared folder, so where a project writes `shared/...`, this repo writes the path from its root (`standards/README.md`, `repo/Taskfile.yml`).

## Conventions

- **Nothing names a project.** The repo is public and every project reads it, so no file holds a project's name, host, IP address, domain or email: not code, examples, comments, tests or the CHANGELOG. Examples are made up (`example`, `example.com`, `/var/www/example.com`, `owner/app`). A project's own details and choices live in its own repo.
- **One version, exact tags.** The whole repo carries the version in `VERSION`, and a project points its submodule and every workflow ref at the same tag, so a release is one tag and there is no moving `v1`. The bump follows what a project must do to take it (CHANGELOG.md's header).
- **The CHANGELOG is written as you go.** Each change a project would notice gets its bullet under `## [Unreleased]` in the same change, written to [What a changelog entry says](standards/docs-and-agents.md#what-a-changelog-entry-says): what changed as the project meets it, naming the task, input, function or file it touches.
- **Comments describe the code.** No comment names a plan, a standards file, a project or a decision, so each still reads true after those move on.
- **One script behind each check.** A shared task and the workflow step that do the same check call the same script (`Invoke-ScriptLint.ps1`, `Sync-RepoFiles.ps1`, `Sync-RunsOn.ps1`, `Update-ChangelogLinks.ps1`, `Test-SharedVersion.ps1`, `Test-ArtifactRetention.ps1`, `typecheck-specs.mjs`, `coverage_floor.py`, `Invoke-GoCoverage.ps1`, `Invoke-PesterSuite.ps1`, `Get-ChangedArea.ps1`, `Invoke-NpmAudit.ps1`, `Invoke-VulnerabilityScan.ps1`), so a project's `task check` and its CI can't drift apart.
- **Pinned tools.** Each workflow takes its tools' versions as inputs with exact defaults, and the matching task runs the same version, so a release is what moves a tool, on purpose.
- **A rule lives once.** A rule is one bullet in one file of `standards/`, ending with how it is checked, and other files link to it. A rule a tool can check goes into that tool's shared config in the same change.
- **The deploy module holds no host details.** Every host, user, path and port comes from a parameter, filled by the project from its git-ignored deploy config.
- **Remote shell is built, never interpolated.** A remote script is a single-quoted here-string whose values arrive as shell variables, set by `Join-ShellScript` and quoted by `ConvertTo-ShellLiteral`, and every value is validated first (`Assert-RemotePath`, `Assert-UnitPath`, `Assert-SafeRemoteName`, `ValidatePattern`). A path with a space or a quote then stays one value instead of changing the command.
- **Check first, record, then change.** A remote step checks everything it can before anything live changes, writes each change to its rollback record before making it, and puts it all back on failure, so a failed or cut-off deploy leaves the host as it was and a retry resumes cleanly.
- **Files on the host are LF, installed where they differ.** A unit, vhost, cron file or job is made LF-only, compared with the live copy (`cmp`) and installed only if it differs, the previous copy kept, so a deploy that changes nothing restarts nothing it needn't.
- **Scripts fail loudly.** Every script starts `#Requires -Version 7.6` and `$ErrorActionPreference = 'Stop'`, sets `$PSNativeCommandUseErrorActionPreference = $false`, and checks `$LASTEXITCODE` after each native call with a message of its own, which a profile's setting can't then pre-empt.
- **The owner commits.** Work happens on `main` and is left uncommitted; the owner commits, tags and releases.

## Known traps

A trap marked *(plink)* applies only to the deploy module's plink transport, and one marked *(Windows)* only on Windows; the rest apply everywhere.

- **A long command over a shared connection.** *(plink)* `plink -share` ends a command over about 16 KB (`FATAL ERROR: Error 109: The pipe has been ended`) before the host runs any of it. So a remote script travels on the SSH client's standard input under a short fixed command that checks its SHA-256 before running it, on OpenSSH too; `Get-SshArgument` refuses a plink command over 8 KB, and a script may be at most 128 KB, the one argument `$SHELL -c` takes. A streamed transfer's command (`Invoke-SshStream`, behind `Invoke-Upload`, `Get-File` and `Sync-LiveFolder`) is the client's command itself, so it stays a few lines, and anything longer is sent as a file first.
- **A remote script has no standard input.** It runs with stdin empty, so nothing in it can swallow the rest of the script; data it needs goes to the host as a file first.
- **CRLF reaching the host.** *(Windows)* A file written on Windows carries CRs, and a CR in a cron line, a unit or a vhost name breaks it with no error. Every script is stripped of CRs before it is sent, each host file goes through `tr -d '\r'`, and a vhost's names are read with CRs dropped.
- **Testing droplet shell in Git Bash.** *(Windows)* Git Bash drops CRs and has no systemd, so a CRLF bug or a unit that won't start passes there. Replay remote shell in WSL Ubuntu (`wsl.exe -d Ubuntu -u root`, from PowerShell): it has the real systemd, cron and Apache (installed, disabled). A test that touches `/etc/apache2` copies it first and puts it back after.
- **PSScriptAnalyzer crashing cold.** 1.25.0 races with itself on a file the size of `SharedDeploy.psm1` and throws a NullReferenceException in `UseCorrectCasing`. That is not a finding: `Invoke-ScriptLint.ps1` runs the rules apart and retries a crash in a fresh process, so lint through `task shared:lint:scripts`, not a bare `Invoke-ScriptAnalyzer`.
- **A module can't set a script's preferences.** Preference variables and a `trap` don't reach a deploy script from the module, so the script keeps its own `$ErrorActionPreference`, `$PSNativeCommandUseErrorActionPreference` and `trap` lines (deploy/pwsh/README.md, Importing it).
- **The wrong tar.** *(Windows)* Git's GNU tar can come first on PATH and reads `C:\...` as a remote host, so local tar is always Windows' own (`Resolve-TarTool`). GNU tar's default format mangles a UTF-8 name when Windows' tar unpacks it, so the host writes pax (`--format=pax`) for anything Windows unpacks. GNU tar's `--exclude`, `--anchored` and the like are positional and go before the files they apply to.
- **npm through cmd.exe.** *(Windows)* `npm.cmd` runs through cmd.exe, which drops a `^` and reads `<` and `>` as redirects, so a version range is quoted there; and splatting a lone string hands npm one character per argument, so arguments are always arrays.
- **A native command's output in a console that isn't UTF-8.** *(Windows)* PowerShell decodes it in the console's code page, but git, gh and npm write UTF-8, so a path with a letter outside ASCII comes back garbled, and git's listings also quote such a path unless `core.quotePath` is off. So a script reads them inside `Invoke-Utf8Output` (`repo/Utf8Output.psm1`), and a git listing runs with `-c core.quotePath=false`. The module puts the console's encoding back after each block, because the console is shared with the shell that started the script and would otherwise stay on UTF-8.
- **`ufw limit ssh`.** The host refuses an address after six connections in 30 seconds, so every remote command rides the one held connection, and nothing starts a second holder or master. The only other connections are plink's large transfers', and `Wait-ConnectionSlot` runs before each one the module opens (the holder's and master's too), keeping them to four in any 30 seconds.
- **A shared connection's small window.** *(plink)* A channel of a `plink -share` connection keeps PuTTY's small fixed window, so it moves one window a round trip: about 0.5 MB/s at 30 ms, where a plink of its own (`-noshare`, with `-a -x` so PuTTY's simple mode applies) moves about 8 MB/s. So a transfer of 1 MB or more (`$script:OwnConnectionBytes`) runs on its own connection: `Invoke-SshStream -Own`, chosen by `Test-OwnConnection` for `Invoke-Upload`, `Send-File`, `Get-File` and `Sync-LiveFolder`. An OpenSSH channel opens a 2 MB window and outruns a connection of its own, so OpenSSH never takes one.
- **`Start-Process`'s redirection off Windows.** It copies a redirected stream as lines of text, so bytes change (519 became 1,030 in a test). The module's transfers copy the client's own pipes (`Invoke-SshStream`); nothing that runs off Windows sends bytes through `Start-Process -RedirectStandard*`.
- **An OpenSSH command with its master gone.** ssh then quietly opens a connection of its own, which `ufw limit ssh` counts and the module doesn't. So every command on the master carries a `ProxyCommand` guard that fails at once in that connection's place, saying so, and the retry reconnects.
- **An OpenSSH master on a path already taken.** ssh then runs unshared, in the foreground, and never returns. `Connect-SshMasterOnce` removes the path first, and kills an ssh that hasn't moved to the background by the timeout.
- **PowerShell's exit event.** `PowerShell.Exiting` runs when an interactive PowerShell exits, never for a script run with `-File` or `-Command`, on Windows or Linux, so it is no fallback for a deploy script that ends without `Close-DeployConnection`. A plink holder's job object ends it on Windows, and `Remove-StaleSshFolder` ends an OpenSSH master left behind the next time a connection opens.
- **A fingerprint pin on OpenSSH.** `KnownHostsCommand` vouches for a key only once the host has offered it, and the host offers ed25519 first, so a bare `SHA256:` pin must be the ed25519 key's. A pin of another key carries its type, which sets `HostKeyAlgorithms`, or is the key itself.
- **A bracketed IPv6 address for ssh.** ssh takes `user@2001:db8::1` bare and looks `user@[2001:db8::1]` up as a name, so OpenSSH gets a `VpsHost` without its brackets.
- **`CreateDirectory` with a mode on a folder already there.** `[IO.Directory]::CreateDirectory($path, $mode)` returns a folder that exists as it is, with its own owner and mode and no error. So a private folder gets a name no one can guess, and its mode and link type are checked after it is made.
- **An outside action's tag.** Its owner can move a tag to other code, and an action that publishes no `vN` tag (uv's setup action) resolves to nothing at `@vN` and stops every run. So an action from outside GitHub's own `actions/` is pinned to the full commit of an exact release, the release in a comment after it, which Dependabot moves together (standards/security.md, Dependencies).
- **A package version that doesn't move.** npm refreshes a project's copy of `lint/web` or `test/a11y` only when its `version` changes, so the release task sets both to the release's number; nothing else edits them.
- **A binary in the repo.** `*.exe` and build output are ignored, since a Windows build once shipped inside `lint/go`; the sync tool runs with `go run`.
- **Pester's `-ForEach` data.** A case table is built at discovery, before `BeforeAll` runs, so a variable `BeforeAll` sets is empty in it: the data holds a placeholder (`{root}`) that the `It` block fills in.
- **Putting back a variable that wasn't set.** PowerShell hands .NET an empty string for `$null`, so `[Environment]::SetEnvironmentVariable($name, $null)` leaves the variable set and empty, and git then stops on an empty `GIT_DIR` with "The empty string is not a valid path". A suite saves and puts back variables with `tests/Scratch.psm1`'s `Save-Environment` and `Restore-Environment`, which remove one that wasn't set.
- **A closure in a suite.** A script block made with `GetNewClosure()` runs in a module of its own, so it sees only the variables of the scope that made it: a stand-in's handler that reads the suite's `$fake` or calls its helpers is a plain script block, which finds them when the script under test calls it.
- **systemd's start limit.** Failed restarts can use it up, and systemd then refuses the rollback's restart and leaves the service down, so every restart in a rollback runs `systemctl reset-failed` first.
- **A lock a hook's child inherits.** `flock` holds while any process has the descriptor open, so a daemon a project's hook starts would keep the step's lock after the step ends. A step runs each hook as `{ hook; } 8>&-`, in the step's own shell with the lock's descriptor closed.
- **A oneshot's run in the journal.** Once `systemctl start` of a oneshot returns, `systemctl show -p InvocationID` is empty, so nothing names that run's lines. A step that reads them takes a journal cursor before the start and reads after it (`--after-cursor`).
- **A packaged app's AppData.** *(Windows)* A process started from a packaged Windows app (a terminal inside one, an agent's shell) writes to its own copy of AppData, which a scheduled task never sees, so `runner/` keeps its state in `%USERPROFILE%\.ci-runner`.
- **A pipe from PowerShell into `wsl.exe`.** *(Windows)* Each line arrives with a CR after it, so whatever reads it in the distro drops CRs first, as `runner/CiRunner.psm1` does with `tr -d "\r"` before each script or file it pipes in.
- **A tar on `docker build`'s standard input.** It tells a tar from a Dockerfile by the first 1 KB, which a pax tar, .NET's default, fills with an extended header, so the tar is read as a Dockerfile; `runner/` writes ustar.
- **A tool's flags through `pwsh -File`.** A script's parameters take `-v`, `-e` and the like for PowerShell's own common parameters, and `--` is refused, so a script that hands a tool its arguments as they come (`ci/go-tool.sh`) is bash.
- **`wsl.exe --` goes through a shell.** *(Windows)* It hands the rest of the line to the distro's shell, which re-splits and expands it; `--exec` passes each argument as it is, so `runner/` always uses `--exec`.
- **`task shared:update` hands over.** The script checks out the new tag, then runs that release's own copy for the rest, so a change to what the update does reaches a project when it moves to the release that has the change, run by that release's code.
- **The newest .NET SDK wins.** `dotnet` builds with the newest SDK in its own folder unless a `global.json` says otherwise, and `setup-dotnet` installs beside the ones GitHub's image already holds, so asking for 10.0.x there still built with 11, whose analyzers report more. `dotnet.yml` sets `DOTNET_INSTALL_DIR` to an empty folder on a GitHub-hosted runner, and leaves it alone on a self-hosted one, where the SDK is baked into the default folder.
- **A command for `Invoke-CiCheck.ps1` is bash's.** It runs in bash, and the pwsh step passes it in single quotes, so a value the step sets in `env:` is written `$NAME` and bash expands it; in double quotes PowerShell would expand it first, to nothing.
- **A skipped job skips what needs it.** A job whose area didn't change is skipped, and so is every job that needs it, a release job or an end-to-end suite included, unless that job's `if:` starts `!failure() && !cancelled()`.
- **A file a project's Prettier checks.** A JSON or JSONC file the tooling writes into a project (`tsconfig.vitest.json`) is written as Prettier writes it, short arrays on one line, or the project's format check fails.
- **`docker build --quiet` hides why it failed.** BuildKit then prints the failing step and its exit code but nothing the step wrote, so a refused checksum reads as `exit code: 1`. `Build-CiImage` builds with `--progress=plain` and throws with the log's last 30 lines.
- **Python's `random` under Hypothesis.** Hypothesis seeds it anew for every test case, so whatever `test/e2e/api_hooks.py` draws from it comes out the same each time, and every request came from one address; the hooks draw from `SystemRandom`.
- **A taint analysis that sees nothing.** Psalm drops a value's trail at a class it can't find and at a framework's own request methods, and then passes. `Invoke-TaintAnalysis.ps1` fails on the first; only a stub, proven by a planted `$_GET`, covers the second.
- **A baked tool its setup action doesn't see.** A setup action that finds nothing where it looks downloads the tool instead, with no error, so a tool baked in the wrong place costs only time. The tool cache folder is `<tool>/<version>/<arch>` with `<arch>.complete` beside it, `x64` for Go and Node but `x86_64` for uv; `setup-uv`'s `require-checksums` names uv's folder `uv-<sha256>`; `setup-dotnet` asks online for a newer SDK unless `check-latest` (or `DOTNET_CHECK_LATEST`) is false; and `setup-uv` points `UV_PYTHON_INSTALL_DIR` at `~/.local/share/uv/python` only on a self-hosted runner. `toolchains.sh check` runs each tool from where its action looks, but only a job's log shows the action taking it ("Found in cache").

## Recipes

### A rule

1. Find the area's file in `standards/` (the table in [standards/README.md](standards/README.md)), and write the rule as one bullet there: plain, specific, and ending with how it is checked (`[lint: tool rule]`, `[CI]`, `[module]`, `[test]`, `[axe]` or `[review]`).
2. Link to it from anywhere else that needs it rather than repeating it.
3. If a tool can check it, add it to the tool's shared config in this change, and mark the rule with the tool.
4. A new file in `standards/` gets its row in the README's table.
5. Note it under Unreleased (Added, or Changed for a rule that moves), then run `task check`.

### A workflow

1. Add `.github/workflows/<name>.yml` with `on: workflow_call`, each input described and defaulted, and its tools' versions as inputs.
2. Head it with a comment saying what it runs and the call, `uses: jwill89/shared-tooling/.github/workflows/<name>.yml@v1.0.0`.
3. Give it `permissions: contents: read`, and more only on the job that needs it; check out with `persist-credentials: false`.
4. Pin each of GitHub's own actions to a tag that exists (`actions/checkout@v7`), and any other to the full commit of an exact release, with the release in a comment after it (`astral-sh/setup-uv@<commit> # v10.4.2`).
5. Run each check through the script a shared task runs, adding that task to `repo/Taskfile.yml` in the same change, and run it in a `pwsh` step through `ci/Invoke-CiCheck.ps1` (`-Name`, and `-Command` as bash reads it), with `CI_TOOLS` set on the job; end the job with the two CI report steps the others end with.
6. Where this repo can run it on itself, call it from `ci.yml` by its local path.
7. Add it to the README's list of workflows and the CI example where projects call it, note it under Unreleased, and run `task check` (actionlint).

### A deploy-module function

1. Write it in `deploy/pwsh/SharedDeploy.psm1`, in the region it belongs to, with an approved verb; a helper it alone needs goes under Private helpers and is not exported.
2. Give it full comment-based help: a one-line synopsis, a description of what happens in order and what is left as it was when it fails, every parameter, and an example with made-up paths.
3. Validate every value bound for the host, and pass each as a variable through `Join-ShellScript`, never inside the shell text.
4. A remote step offers `-AsScript` (and `-AsStep` for a step of `Invoke-DeployBundle` or a swap's hook), `-Connection` and `-NoRetry`, prints its host output indented, and throws saying what was left.
5. Export it twice: `FunctionsToExport` in `SharedDeploy.psd1` and `Export-ModuleMember` at the foot of the `.psm1`.
6. Add its line under Functions in [deploy/pwsh/README.md](deploy/pwsh/README.md), and an example under More shapes for a new shape; a rule it carries out goes in `standards/deploy-and-ops.md`, marked `[module]`.
7. Test it in `tests/deploy`: a suite tagged `RemoteShell` runs its `-AsScript` output as root on the host through `LinuxHost.psm1`, a plain run, each failure it rolls back, and each point its record marks cut off (`-KillBefore`, `Get-KillOnceLine`) and run again; an untagged suite covers its PowerShell side with `Invoke-SshOnce` and `Invoke-SshStream` mocked (`Mock -ModuleName SharedDeploy`); then `task test` and PSScriptAnalyzer.
8. Note it under Unreleased.

### A lint config

1. Put the file under `lint/<target>/`.
2. For `lint/web`: add it to `package.json`'s `exports` and `files`, with type declarations where a TypeScript config imports it; a new dependency goes under `dependencies` unless the project must hold its own copy (a peer); run `npm install` in `lint/web` so the lockfile follows; add a load check to `scripts/test-presets.mjs`, a fixture under `lint/web/fixtures/` with the findings the config should report listed there, and a row to [lint/web/README.md](lint/web/README.md).
3. For another stack: say how a project points at it under "Adding it to a project" in the README, and load it in this repo's `task lint`, as `lint:python` loads `ruff.toml`.
4. A changed rule in `lint/web` changes the findings `scripts/test-presets.mjs` expects from its fixtures, in the same change.
5. Note it under Unreleased: a new rule is a minor release, since it can raise findings in a project.

### Testing a change

- A script under `repo/` or `test/web/` runs on a scratch copy, never on a real project: a throwaway git repo with a made-up origin and tags for `Update-ChangelogLinks.ps1`, a scratch front end with its own `npm install` for `test/web/typecheck-specs.mjs`, a scratch folder for `Sync-RepoFiles.ps1`.
- A script's suite (`tests/<its folder>/<Name>.Tests.ps1`) runs it in Pester's own process, in a scratch folder from `tests/Scratch.psm1` (`Get-ScratchFolder`, `Initialize-ScratchRepo`, with git kept from this machine's settings by `Enter-ScratchGit`), and fakes only what leaves the machine, or would act on it outside the scratch folder (the "CI runners" task): a stand-in function the suite defines (gh, npm's registry, OSV-Scanner, `Get-ScheduledTask`) or a `Mock`.
- Changed remote shell is replayed by the `RemoteShell` suites, which `task test` runs as root in WSL Ubuntu and `ci.yml`'s deploy job on GitHub's `ubuntu-24.04`.
- Then one full `task check`, logged to a file, and the failures read from it.

### A release

1. Dalamud's newest release is the one `ci/Get-Dalamud.ps1` holds to: `gh api 'repos/goatcorp/dalamud-distrib/commits?path=latest.zip&per_page=1' --jq '.[0].sha, .[0].commit.message'` names the commit that carries it, and `curl -fsSL https://raw.githubusercontent.com/goatcorp/dalamud-distrib/<commit>/latest.zip | sha256sum` its checksum.
2. Everything the release changes is noted under Unreleased, and `task check` passes, which replays the deploy module's remote shell in WSL.
3. The owner commits on a clean `main`, then runs `task release -- X.Y.Z`. It refuses a dirty tree, another branch, a tag that exists, a version not above the current one, or an empty Unreleased; otherwise it sets the version in `VERSION`, in `lint/web`'s and `test/a11y`'s `package.json` and lockfiles and in the module's manifest, turns Unreleased into the release's dated section with its compare links, commits, and tags.
4. The owner pushes both by name: `git push origin main vX.Y.Z`.
5. Each project takes it when it's ready, with `task shared:update -- vX.Y.Z`.

## Version holds

- **TypeScript `~6.0.3`**, `lint/web`'s peer range: typescript-eslint supports TypeScript below 6.1, and vue-tsc can't run on 7 yet, though its peer range doesn't say so. The hold ends when both support 7.1; the range then moves with the Dependabot ignore in `repo/dependabot.example.yml` (packages.md, Front end).

## Departures from the standards

- `ci.yml` calls the shared workflows by their local path, not by a release's tag: it checks the workflows as they are on `main`, before any release carries them to a project (docs-and-agents.md, Working in a repo).

## Not yet meeting the standards

None.
