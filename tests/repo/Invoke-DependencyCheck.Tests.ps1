#Requires -Version 7.4
# repo/Invoke-DependencyCheck.ps1, run in this process on scratch repos whose path holds a
# space and a letter outside ASCII, git reading none of this machine's settings. Each case's
# repo holds one ecosystem's files. What would reach the network is a stand-in that answers as
# the tool does, from recorded-shape output: npm (outdated, view, install, ci --dry-run), go
# (mod edit, list -m -u, get, mod tidy), composer, dotnet, uv, gh (an action's latest release)
# and PyPI (Invoke-RestMethod, mocked). node, which runs npm-take-updates.mjs (tested on its
# own by scripts/test-npm-take-updates.mjs), is a stand-in too. Each stand-in records its
# calls; each case checks the report, the warnings, the objects -PassThru returns, and the
# calls an update makes.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../Scratch.psm1') -Force
    $check = Join-Path $PSScriptRoot '../../repo/Invoke-DependencyCheck.ps1'
    $takeUpdates = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '../../repo/npm-take-updates.mjs')).ProviderPath
    $scratch = Get-ScratchFolder -Name 'dependency-check-test'
    $git = Enter-ScratchGit -Folder $scratch

    # Each stand-in records its call and hands it to its handler in $fake, which answers and
    # sets the exit code.
    $fake = @{}
    function npm { $fake.Calls.Add("npm $args"); & $fake.Npm @args }
    function go { $fake.Calls.Add("go $args"); & $fake.Go @args }
    function composer { $fake.Calls.Add("composer $args"); & $fake.Composer @args }
    function dotnet { $fake.Calls.Add("dotnet $args"); & $fake.Dotnet @args }
    function uv { $fake.Calls.Add("uv $args (in $(Split-Path -Leaf (Get-Location).Path))"); & $fake.Uv @args }
    function gh { $fake.Calls.Add("gh $args"); & $fake.Gh @args }
    # Set as an item, since PSScriptAnalyzer takes a function named node for DSC's keyword.
    Set-Item -LiteralPath function:node -Value { $fake.Calls.Add("node $args"); & $fake.Node @args }

    # Answers from a list, one a call, the last answer kept for every call after.
    function Get-Next {
        param([string] $Key)
        $list = @($fake[$Key])
        $at = [int]$fake["$Key-at"]
        $fake["$Key-at"] = $at + 1
        $list[[Math]::Min($at, $list.Count - 1)]
    }

    # A repo tracking the files given, node_modules and .venv ignored.
    function Initialize-Repo {
        param([System.Collections.IDictionary] $File)
        $all = [ordered]@{ '.gitignore' = "node_modules/`n.venv/`n" }
        foreach ($item in $File.GetEnumerator()) {
            $all[$item.Key] = $item.Value
        }
        Initialize-ScratchRepo -Path (Join-Path $scratch ([guid]::NewGuid().ToString('N').Substring(0, 8))) -File $all
    }

    # Runs the script in this process; returns every line it wrote, the warnings apart, the
    # objects it returned, what it sent to the host, and the error it stopped with.
    function Invoke-DependencyScan {
        param([hashtable] $Parameters)
        $lines = [System.Collections.Generic.List[string]]::new()
        $warnings = [System.Collections.Generic.List[string]]::new()
        $objects = [System.Collections.Generic.List[object]]::new()
        $thrown = $null
        try {
            & $check @Parameters *>&1 | ForEach-Object {
                if ($_ -is [System.Management.Automation.WarningRecord]) {
                    $warnings.Add($_.Message)
                } elseif ($_.PSObject.Properties['Ecosystem']) {
                    $objects.Add($_)
                } else {
                    $lines.Add("$_")
                }
            }
        } catch {
            $thrown = "$_"
        }
        [pscustomobject]@{
            Lines    = $lines.ToArray()
            Output   = $lines -join "`n"
            Warnings = $warnings.ToArray()
            Objects  = $objects.ToArray()
            Hosted   = $fake.Hosted.ToArray()
            Thrown   = $thrown
        }
    }

    # An entry as -PassThru returns it, written the way a case reads it.
    function Format-Entry {
        param([object] $Entry)
        '{0} {1} {2} {3}->{4} {5} {6}' -f $Entry.Ecosystem, $Entry.Directory, $Entry.Name, $Entry.Current, $Entry.Target, $Entry.Kind, $(if ($Entry.InRange) { 'in' } else { 'out' })
    }
}

AfterAll {
    Exit-ScratchGit -Saved $git
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Invoke-DependencyCheck.ps1' {
    BeforeEach {
        $fake.Calls = [System.Collections.Generic.List[string]]::new()
        $fake.Hosted = [System.Collections.Generic.List[string]]::new()
        foreach ($key in @($fake.Keys | Where-Object { $_ -like '*-at' })) {
            $fake.Remove($key)
        }
        $fake.Npm = { $global:LASTEXITCODE = 0 }
        $fake.Go = { $global:LASTEXITCODE = 0 }
        $fake.Composer = { $global:LASTEXITCODE = 0 }
        $fake.Dotnet = { $global:LASTEXITCODE = 0 }
        $fake.Uv = { $global:LASTEXITCODE = 0 }
        $fake.Gh = { $global:LASTEXITCODE = 1 }
        $fake.Node = { $global:LASTEXITCODE = 0 }
        Mock Out-Host { foreach ($item in @($input) + @($InputObject)) { if ($null -ne $item) { $fake.Hosted.Add("$item") } } }
    }

    It 'says a repo with nothing to update is up to date' {
        $repo = Initialize-Repo -File @{ 'README.md' = "# App`n" }
        $run = Invoke-DependencyScan -Parameters @{ Path = $repo }
        $run.Thrown | Should -BeNullOrEmpty -Because $run.Output
        $run.Lines | Should -Be 'Up to date: Dependabot has nothing to open.'
        $fake.Calls | Should -HaveCount 0
    }

    Context 'npm' {
        BeforeAll {
            $manifest = @{
                name            = 'web'
                dependencies    = [ordered]@{ vue = '^3.4.0'; vue2 = 'npm:vue@^2.7.0'; 'local-lib' = 'file:../lib'; pinned = '1.2.3' }
                devDependencies = [ordered]@{ eslint = '~9.0.0'; typescript = '~6.0.3'; '@types/node' = '^24.0.0'; 'next-major' = '^2.0.0' }
            } | ConvertTo-Json
            $dependabot = @'
version: 2
updates:
  # The front end.
  - package-ecosystem: "npm"
    directory: "/web"
    schedule:
      interval: weekly
    ignore:
      - dependency-name: typescript
        update-types: ["version-update:semver-minor", "version-update:semver-major"]
      - dependency-name: "@types/*"
  - package-ecosystem: gomod
    directory: /
    ignore:
      - dependency-name: example.com/held
        versions: ["v0.30.0"]
'@
            $outdated = [ordered]@{
                vue                 = @{ current = '3.4.0'; wanted = '3.4.21'; latest = '3.5.13' }
                eslint              = @{ current = '9.0.0'; wanted = '9.0.1'; latest = '10.0.0' }
                'vue2:vue@^2.7.0'   = @{ current = '2.7.0'; wanted = '2.7.16'; latest = '3.5.13' }
                'local-lib'         = @{ current = '1.0.0'; wanted = '1.0.0'; latest = '2.0.0' }
                '@jwill89/lint-web' = @{ current = '2.0.0'; wanted = '2.0.0'; latest = '3.0.0' }
                'not-installed'     = @{ wanted = '1.0.0'; latest = '1.0.0' }
                typescript          = @{ current = '6.0.3'; wanted = '6.0.3'; latest = '6.1.2' }
                '@types/node'       = @{ current = '24.0.0'; wanted = '24.3.0'; latest = '24.3.0' }
                pinned              = @{ current = '1.2.3'; wanted = '1.2.3'; latest = '1.4.0' }
                'next-major'        = @{ current = '2.0.0'; wanted = '2.0.0'; latest = '3.0.0' }
            } | ConvertTo-Json
            # npm outdated and npm view, as npm answers them.
            $npmAnswers = {
                switch ($args[0]) {
                    'outdated' { Get-Next -Key 'Outdated'; $global:LASTEXITCODE = 1 }
                    'view' {
                        $global:LASTEXITCODE = 0
                        switch ($args[1]) {
                            'eslint@9.x' { '["9.0.0", "9.39.1", "9.4.0", "9.40.0-beta.1"]' }
                            'next-major@2.x' { '"2.0.0"' }
                            default { $global:LASTEXITCODE = 1 }
                        }
                    }
                    'ci' { $answer = Get-Next -Key 'CiDry'; $answer.Lines; $global:LASTEXITCODE = $answer.Code }
                    default { $global:LASTEXITCODE = 0 }
                }
            }
        }

        BeforeEach {
            $repo = Initialize-Repo -File ([ordered]@{
                    'web/package.json'         = $manifest
                    'web/package-lock.json'    = "{}`n"
                    'shared/package-lock.json' = "{}`n"
                    '.github/dependabot.yml'   = $dependabot
                })
            $null = New-Item -ItemType Directory -Path (Join-Path $repo 'web/node_modules')
            $fake.Npm = $npmAnswers
            $fake.Outdated = @($outdated)
            $fake.CiDry = @(@{ Lines = @(); Code = 0 })
        }

        It 'lists the updates Dependabot would open, in range and not, as it reads them' {
            $run = Invoke-DependencyScan -Parameters @{ Path = $repo }
            $run.Thrown | Should -BeNullOrEmpty -Because $run.Output
            $run.Lines | Should -Be @(
                'In range, which Dependabot groups into one pull request per ecosystem (task shared:deps:update takes them):'
                '  npm (web)'
                '    vue 3.4.0 -> 3.5.13 (minor)'
                '    eslint 9.0.0 -> 9.39.1 (minor)'
                '    pinned 1.2.3 -> 1.4.0 (minor)'
                'Majors and out-of-range, which Dependabot opens one by one; read their breaking changes first:'
                '  npm (web) eslint 9.0.0 -> 10.0.0'
                '  npm (web) next-major 2.0.0 -> 3.0.0'
                '2 more held back (by .github/dependabot.yml, a Composer conflict, or a package that depends on them), left out.'
                '2 npm dependencies named by alias, path, git or URL (vue2 (web), local-lib (web)), left out: they have no registry range to raise, and move by hand.'
            )
            $fake.Calls | Should -Contain 'npm outdated --json --prefix web'
            $fake.Calls | Should -Contain 'npm view eslint@9.x version --json --prefix web'
            $fake.Calls -join "`n" | Should -Not -BeLikeExactly '*shared*'
        }

        It 'leaves out a release younger than the project''s min-release-age, save a package it exempts' {
            # npm config get answers from the project's .npmrc; npm view's dates are eslint's.
            $fake.Answers = $npmAnswers
            $fake.Time = [ordered]@{
                created         = '2025-01-01T00:00:00.000Z'
                '9.0.0'         = '2025-01-01T00:00:00.000Z'
                '9.4.0'         = '2025-06-01T00:00:00.000Z'
                '9.39.1'        = [datetime]::UtcNow.AddDays(-1).ToString('o')
                '9.40.0-beta.1' = '2025-06-02T00:00:00.000Z'
            } | ConvertTo-Json
            $fake.Exempt = '@awesome.me/*,next-*'
            $fake.Npm = {
                if ($args[0] -eq 'config') {
                    $global:LASTEXITCODE = 0
                    if ($args[2] -eq 'min-release-age') { '3' } else { $fake.Exempt }
                } elseif ($args[0] -eq 'view' -and $args[2] -eq 'time') {
                    $global:LASTEXITCODE = 0
                    if ($args[1] -eq 'eslint') { $fake.Time } else { $global:LASTEXITCODE = 1 }
                } else {
                    & $fake.Answers @args
                }
            }
            $run = Invoke-DependencyScan -Parameters @{ Path = $repo }
            $run.Thrown | Should -BeNullOrEmpty -Because $run.Output
            $run.Lines | Should -Contain '    eslint 9.0.0 -> 9.4.0 (minor)'
            $run.Lines | Should -Contain '  npm (web) next-major 2.0.0 -> 3.0.0'
            $fake.Calls | Should -Contain 'npm config get min-release-age --prefix web'
            $fake.Calls | Should -Contain 'npm view eslint time --json --prefix web'
            $fake.Calls | Should -Not -Contain 'npm view next-major time --json --prefix web'
        }

        It 'returns the updates as objects with -PassThru, saying what it left out as warnings' {
            $null = New-Item -ItemType Directory -Path (Join-Path $repo 'app')
            Add-ScratchFile -Repo $repo -File @{ 'app/package.json' = '{}'; 'app/package-lock.json' = '{}' }
            Invoke-Checked { git -C $repo add -A }
            $run = Invoke-DependencyScan -Parameters @{ Path = $repo; PassThru = $true }
            $run.Objects | ForEach-Object { Format-Entry $_ } | Should -Be @(
                'npm web vue 3.4.0->3.5.13 minor in'
                'npm web eslint 9.0.0->9.39.1 minor in'
                'npm web eslint 9.0.0->10.0.0 major out'
                'npm web pinned 1.2.3->1.4.0 minor in'
                'npm web next-major 2.0.0->3.0.0 major out'
            )
            $run.Lines | Should -HaveCount 0
            $run.Warnings | Should -Be 'npm (app): not installed; run npm ci there first'
        }

        It 'leaves out a folder whose npm outdated fails, naming npm''s error' {
            $fake.Outdated = @('{ "error": { "code": "E401", "summary": "Unable to authenticate", "detail": "Log in again." } }')
            $run = Invoke-DependencyScan -Parameters @{ Path = $repo }
            $run.Warnings | Should -Be 'npm (web): npm outdated failed: Unable to authenticate Log in again.'
            $run.Lines | Should -Be 'Up to date: Dependabot has nothing to open.'
        }

        It 'leaves out a folder whose npm outdated made no report' {
            $fake.Outdated = @('npm ERR! something broke')
            (Invoke-DependencyScan -Parameters @{ Path = $repo }).Warnings | Should -Be 'npm (web): npm outdated made no report (exit 1)'
        }

        It 'reads an empty answer with exit 0 as nothing outdated' {
            $fake.Npm = { $global:LASTEXITCODE = 0 }
            $run = Invoke-DependencyScan -Parameters @{ Path = $repo }
            $run.Warnings | Should -HaveCount 0
            $run.Lines | Should -Be 'Up to date: Dependabot has nothing to open.'
        }

        It 'takes the in-range updates: ranges raised, npm install, the lockfile checked, and the folder looked at again' {
            $fake.Outdated = @($outdated, '{}')
            $run = Invoke-DependencyScan -Parameters @{ Path = $repo; Update = $true; PassThru = $true }
            $run.Thrown | Should -BeNullOrEmpty -Because $run.Output
            $run.Objects | ForEach-Object Name | Should -Be @('vue', 'eslint', 'pinned')
            $run.Hosted | Should -Be '== npm (web): vue, eslint, pinned'
            $fake.Calls | Should -Contain "node $takeUpdates web vue@3.5.13 eslint@9.39.1 pinned@1.4.0"
            $after = @($fake.Calls | Select-Object -Skip ([array]::IndexOf($fake.Calls.ToArray(), "node $takeUpdates web vue@3.5.13 eslint@9.39.1 pinned@1.4.0")))
            $after[1..4] | Should -Be @('npm install --no-audit --prefix web', 'npm ci --dry-run --no-audit --no-fund --prefix web', 'npm config get min-release-age --prefix web', 'npm outdated --json --prefix web')
        }

        It 'says how many it took without -PassThru' {
            $fake.Outdated = @($outdated, '{}')
            $run = Invoke-DependencyScan -Parameters @{ Path = $repo; Update = $true }
            $run.Lines | Should -Be 'Took 3 of 3 in-range update(s).'
        }

        It 'names an update still on offer after the update as not taken' {
            $run = Invoke-DependencyScan -Parameters @{ Path = $repo; Update = $true }
            $run.Warnings | Should -Be 'Not taken, still on offer after the update, since something they depend on or that depends on them holds them back: vue 3.5.13, eslint 9.39.1, pinned 1.4.0'
            $run.Lines | Should -Be 'Took 0 of 3 in-range update(s).'
        }

        It 'resolves the lockfile again when npm ci would refuse it' {
            $fake.Outdated = @($outdated, '{}')
            $fake.CiDry = @(@{ Lines = @('npm error code EUSAGE', 'npm error Missing: picomatch@4.0.3 from lock file', 'npm error Invalid: lock file''s vite@7.0.0 does not satisfy vite@7.1.0'); Code = 1 }, @{ Lines = @(); Code = 0 })
            $run = Invoke-DependencyScan -Parameters @{ Path = $repo; Update = $true }
            $run.Thrown | Should -BeNullOrEmpty -Because $run.Output
            $run.Hosted | Should -Contain '  npm ci would refuse the lockfile (Missing: picomatch@4.0.3 from lock file; Invalid: lock file''s vite@7.0.0 does not satisfy vite@7.1.0); resolving it again with npm install --package-lock-only.'
            $fake.Calls | Should -Contain 'npm install --package-lock-only --no-audit --prefix web'
        }

        It 'stops when npm ci still refuses the lockfile, naming npm''s first error' {
            $fake.CiDry = @(@{ Lines = @('npm warn old lockfile', 'npm error code ERESOLVE', 'npm error more'); Code = 1 })
            $run = Invoke-DependencyScan -Parameters @{ Path = $repo; Update = $true }
            $run.Thrown | Should -BeExactly 'npm ci still refuses the lockfile in web: code ERESOLVE.'
        }

        It 'stops when npm ci refuses the lockfile without a word' {
            $fake.CiDry = @(@{ Lines = @(); Code = 7 })
            (Invoke-DependencyScan -Parameters @{ Path = $repo; Update = $true }).Thrown | Should -BeExactly 'npm ci still refuses the lockfile in web: npm ci --dry-run exited 7.'
        }

        It 'stops when raising the ranges fails' {
            $fake.Node = { $global:LASTEXITCODE = 1 }
            (Invoke-DependencyScan -Parameters @{ Path = $repo; Update = $true }).Thrown | Should -BeExactly 'Raising the npm ranges failed in web.'
        }

        It 'stops when npm install fails' {
            $fake.Npm = { if ($args[0] -eq 'install') { $global:LASTEXITCODE = 1 } else { & $npmAnswers @args } }
            (Invoke-DependencyScan -Parameters @{ Path = $repo; Update = $true }).Thrown | Should -BeExactly 'npm install failed in web.'
        }

        It 'takes only the in-range entries it is given, without a scan of its own first' {
            $fake.Outdated = @('{}')
            $entries = @(
                [pscustomobject]@{ Ecosystem = 'npm'; Directory = 'web'; Name = 'vue'; Current = '3.4.0'; Target = '3.5.13'; Kind = 'minor'; InRange = $true; Project = '' }
                [pscustomobject]@{ Ecosystem = 'npm'; Directory = 'web'; Name = 'eslint'; Current = '9.0.0'; Target = '10.0.0'; Kind = 'major'; InRange = $false; Project = '' }
            )
            $run = Invoke-DependencyScan -Parameters @{ Path = $repo; Update = $true; Entry = $entries; PassThru = $true }
            $run.Objects.Name | Should -Be 'vue'
            $fake.Calls[0] | Should -Be "node $takeUpdates web vue@3.5.13"
        }

        It 'says when there is nothing in range to take' {
            $fake.Outdated = @('{}')
            $run = Invoke-DependencyScan -Parameters @{ Path = $repo; Update = $true }
            $run.Lines | Should -Be 'Nothing in range to take.'
        }
    }

    Context 'Go' {
        BeforeEach {
            $repo = Initialize-Repo -File ([ordered]@{
                    'api/go.mod'             = "module example.com/api`n"
                    '.github/dependabot.yml' = "version: 2`nupdates:`n  - package-ecosystem: gomod`n    directory: /api`n    ignore:`n      - dependency-name: example.com/held`n        versions: [`"v0.30.0`"]`n"
                })
            $fake.Go = {
                $global:LASTEXITCODE = 0
                switch ($args[2]) {
                    'mod' {
                        if ($args[3] -eq 'edit') {
                            '{ "Module": { "Path": "example.com/api" }, "Require": [ { "Path": "github.com/a/b", "Version": "v1.2.0" }, { "Path": "modernc.org/libc", "Version": "v1.55.0" }, { "Path": "modernc.org/sqlite", "Version": "v1.30.0" }, { "Path": "example.com/indirect", "Version": "v0.1.0", "Indirect": true }, { "Path": "example.com/held", "Version": "v0.29.0" }, { "Path": "example.com/big", "Version": "v1.9.0" } ] }'
                        }
                    }
                    'list' { 'github.com/a/b v1.2.0 v1.3.0', 'modernc.org/sqlite v1.30.0 v1.30.1', 'example.com/held v0.29.0 v0.30.0', 'example.com/big v1.9.0 v2.0.0', '' }
                }
            }
        }

        It 'asks about the direct requirements alone, libc left to move with sqlite, and lists their updates' {
            $run = Invoke-DependencyScan -Parameters @{ Path = $repo; PassThru = $true }
            $run.Thrown | Should -BeNullOrEmpty -Because $run.Output
            $fake.Calls | Should -Contain 'go -C api list -m -u -f {{if .Update}}{{.Path}} {{.Version}} {{.Update.Version}}{{end}} github.com/a/b modernc.org/sqlite example.com/held example.com/big'
            $run.Objects | ForEach-Object { Format-Entry $_ } | Should -Be @(
                'gomod api github.com/a/b v1.2.0->v1.3.0 minor in'
                'gomod api modernc.org/sqlite v1.30.0->v1.30.1 patch in'
                'gomod api example.com/big v1.9.0->v2.0.0 major out'
            )
        }

        It 'counts the update a held version names as held back' {
            (Invoke-DependencyScan -Parameters @{ Path = $repo }).Lines | Should -Contain '1 more held back (by .github/dependabot.yml, a Composer conflict, or a package that depends on them), left out.'
        }

        It 'leaves out a module whose go mod edit fails, naming go''s message' {
            $fake.Go = { $global:LASTEXITCODE = 1; 'go: errors parsing go.mod' }
            (Invoke-DependencyScan -Parameters @{ Path = $repo }).Warnings | Should -Be 'gomod (api): go mod edit -json failed: go: errors parsing go.mod'
        }

        It 'leaves out a module whose go list fails' {
            $edit = $fake.Go
            $fake.Go = { if ($args[2] -eq 'list') { $global:LASTEXITCODE = 1; 'go: no network' } else { & $edit @args } }.GetNewClosure()
            (Invoke-DependencyScan -Parameters @{ Path = $repo }).Warnings | Should -Be 'gomod (api): go list -m -u failed: go: no network'
        }

        It 'takes the in-range updates with go get, then go mod tidy' {
            # The second look at the module finds nothing more to take.
            $fake.GoFirst = $fake.Go
            $fake.Go = {
                if ($args[2] -eq 'list' -and @($fake.Calls | Where-Object { $_ -like 'go -C api list*' }).Count -gt 1) { $global:LASTEXITCODE = 0; return }
                & $fake.GoFirst @args
            }
            $run = Invoke-DependencyScan -Parameters @{ Path = $repo; Update = $true; PassThru = $true }
            $run.Objects.Name | Should -Be @('github.com/a/b', 'modernc.org/sqlite')
            @($fake.Calls | Where-Object { $_ -like 'go -C api get*' -or $_ -like 'go -C api mod tidy' }) | Should -Be @(
                'go -C api get github.com/a/b@v1.3.0', 'go -C api get modernc.org/sqlite@v1.30.1', 'go -C api mod tidy'
            )
        }

        It 'stops when go get fails' {
            $listed = $fake.Go
            $fake.Go = { if ($args[2] -eq 'get') { $global:LASTEXITCODE = 1 } else { & $listed @args } }.GetNewClosure()
            (Invoke-DependencyScan -Parameters @{ Path = $repo; Update = $true }).Thrown | Should -BeExactly 'go get github.com/a/b@v1.3.0 failed.'
        }

        It 'stops when go mod tidy fails' {
            $listed = $fake.Go
            $fake.Go = { if ($args[2] -eq 'mod' -and $args[3] -eq 'tidy') { $global:LASTEXITCODE = 1 } else { & $listed @args } }.GetNewClosure()
            (Invoke-DependencyScan -Parameters @{ Path = $repo; Update = $true }).Thrown | Should -BeExactly 'go mod tidy failed in api.'
        }
    }

    Context 'Composer' {
        BeforeEach {
            $repo = Initialize-Repo -File @{ 'composer.lock' = "{}`n" }
            $fake.Composer = {
                $global:LASTEXITCODE = 0
                switch ($args[0]) {
                    'outdated' {
                        @'
{"installed": [
  {"name": "monolog/monolog", "version": "3.5.0", "latest": "3.8.1", "latest-status": "semver-safe-update"},
  {"name": "phpstan/phpstan", "version": "1.10.0", "latest": "2.1.0", "latest-status": "update-possible"},
  {"name": "rector/rector", "version": "1.0.0", "latest": "1.2.0", "latest-status": "semver-safe-update"},
  {"name": "psr/log", "version": "3.0.2", "latest": "3.0.2", "latest-status": "up-to-date"}
]}
'@
                    }
                    'update' { if ($args -contains '--dry-run') { 'Loading composer repositories', '  - Upgrading monolog/monolog (3.5.0 => 3.8.0)' } }
                }
            }
        }

        It 'lists what the dry run would take, an update another package holds back counted as held' {
            $run = Invoke-DependencyScan -Parameters @{ Path = $repo; PassThru = $true }
            $run.Objects | ForEach-Object { Format-Entry $_ } | Should -Be @(
                'composer . monolog/monolog 3.5.0->3.8.0 minor in'
                'composer . phpstan/phpstan 1.10.0->2.1.0 major out'
            )
            $fake.Calls | Should -Contain 'composer outdated --direct --format=json --working-dir=.'
            (Invoke-DependencyScan -Parameters @{ Path = $repo }).Lines | Should -Contain '1 more held back (by .github/dependabot.yml, a Composer conflict, or a package that depends on them), left out.'
        }

        It 'takes the in-range updates with all their dependencies, then bumps the floors and the lock' {
            $null = Invoke-DependencyScan -Parameters @{ Path = $repo; Update = $true }
            @($fake.Calls | Where-Object { $_ -notlike 'composer outdated*' -and $_ -notlike '*--dry-run*' }) | Should -Be @(
                'composer update monolog/monolog --with-all-dependencies --working-dir=. --no-interaction'
                'composer bump monolog/monolog --working-dir=. --no-interaction'
                'composer update --lock --working-dir=. --no-interaction'
            )
        }

        It 'stops when <Step> fails' -ForEach @(
            @{ Step = 'composer update'; Match = 'update monolog*'; Message = 'composer update failed in ..' }
            @{ Step = 'composer bump'; Match = 'bump*'; Message = 'composer bump failed in ..' }
            @{ Step = 'composer update --lock'; Match = 'update --lock*'; Message = 'composer update --lock failed in ..' }
        ) {
            $answers = $fake.Composer
            $fake.Composer = { if ("$args" -like $Match) { $global:LASTEXITCODE = 1 } else { & $answers @args } }.GetNewClosure()
            (Invoke-DependencyScan -Parameters @{ Path = $repo; Update = $true }).Thrown | Should -BeExactly $Message
        }

        It 'leaves out a lock whose composer outdated fails' {
            $fake.Composer = { $global:LASTEXITCODE = 2 }
            (Invoke-DependencyScan -Parameters @{ Path = $repo }).Warnings | Should -Be 'composer (.): composer outdated failed (exit 2)'
        }

        It 'names a lock whose updates Composer can''t resolve, rather than counting them as held' {
            $answers = $fake.Composer
            $fake.Composer = {
                if ($args -notcontains '--dry-run') { & $answers @args; return }
                $global:LASTEXITCODE = 2
                'Updating dependencies', '  Problem 1', '    - php is present at version 8.5.12 and cannot be modified by Composer', '    - roave/security-advisories dev-latest conflicts with php <8.5.14.'
            }.GetNewClosure()
            $run = Invoke-DependencyScan -Parameters @{ Path = $repo }
            $run.Warnings | Should -Be "composer (.): composer update can't resolve composer.json, so no update can be taken: php is present at version 8.5.12 and cannot be modified by Composer roave/security-advisories dev-latest conflicts with php <8.5.14."
            $run.Lines | Should -Not -Match 'held back'
        }

        It 'reads no answer as nothing outdated' {
            $fake.Composer = { $global:LASTEXITCODE = 0 }
            (Invoke-DependencyScan -Parameters @{ Path = $repo }).Lines | Should -Be 'Up to date: Dependabot has nothing to open.'
        }

        It 'leaves out a lock where composer isn''t there' {
            Mock Get-Command { $null } -ParameterFilter { $Name -eq 'composer' }
            (Invoke-DependencyScan -Parameters @{ Path = $repo }).Warnings | Should -Be 'composer (.): composer is not on PATH'
        }
    }

    Context 'NuGet' {
        BeforeEach {
            $repo = Initialize-Repo -File ([ordered]@{
                    'plugin/Plugin.csproj'     = "<Project Sdk=`"Dalamud.NET.Sdk/13.0.0`">`n  <ItemGroup>`n    <PackageReference Include=`"Serilog`" Version=`"3.1.0`" />`n    <PackageReference Include='Newtonsoft.Json' />`n  </ItemGroup>`n</Project>`n"
                    'Directory.Packages.props' = "<Project><ItemGroup><PackageVersion Update=`"Newtonsoft.Json`" Version=`"12.0.0`" /></ItemGroup></Project>`n"
                })
            $fake.Dotnet = {
                $global:LASTEXITCODE = 0
                if ($args[0] -eq 'list') {
                    @'
{ "projects": [ { "path": "plugin/Plugin.csproj", "frameworks": [
  { "framework": "net9.0", "topLevelPackages": [
    { "id": "Serilog", "resolvedVersion": "3.1.0", "latestVersion": "3.1.1" },
    { "id": "DotNet.ReproducibleBuilds", "resolvedVersion": "1.1.1", "latestVersion": "1.2.0" },
    { "id": "Newtonsoft.Json", "resolvedVersion": "12.0.0", "latestVersion": "13.0.3" },
    { "id": "Polly", "resolvedVersion": "8.0.0", "latestVersion": "8.0.0" } ] },
  { "framework": "net8.0", "topLevelPackages": [
    { "id": "Serilog", "resolvedVersion": "3.1.0", "latestVersion": "3.1.1" } ] } ] } ] }
'@
                }
            }
        }

        It 'lists the packages the project files name, once each, and counts apart one an SDK adds' {
            $run = Invoke-DependencyScan -Parameters @{ Path = $repo }
            $run.Lines | Should -Be @(
                'In range, which Dependabot groups into one pull request per ecosystem (task shared:deps:update takes them):'
                '  nuget (plugin)'
                '    Serilog 3.1.0 -> 3.1.1 (patch)'
                'Majors and out-of-range, which Dependabot opens one by one; read their breaking changes first:'
                '  nuget (plugin) Newtonsoft.Json 12.0.0 -> 13.0.3'
                '1 more an SDK adds rather than a project file (DotNet.ReproducibleBuilds), left out: Dependabot never sees them, and they move with that SDK.'
            )
            $fake.Calls | Should -Contain 'dotnet list plugin/Plugin.csproj package --outdated --format json'
        }

        It 'takes an in-range update with dotnet add package' {
            $null = Invoke-DependencyScan -Parameters @{ Path = $repo; Update = $true }
            $fake.Calls | Should -Contain 'dotnet add plugin/Plugin.csproj package Serilog --version 3.1.1'
        }

        It 'stops when dotnet add package fails' {
            $answers = $fake.Dotnet
            $fake.Dotnet = { if ($args[0] -eq 'add') { $global:LASTEXITCODE = 1 } else { & $answers @args } }.GetNewClosure()
            (Invoke-DependencyScan -Parameters @{ Path = $repo; Update = $true }).Thrown | Should -BeExactly 'dotnet add package Serilog failed.'
        }

        It 'leaves out a project that isn''t restored' {
            $fake.Dotnet = { $global:LASTEXITCODE = 1 }
            (Invoke-DependencyScan -Parameters @{ Path = $repo }).Warnings | Should -Be 'nuget (plugin/Plugin.csproj): not restored; build it once first'
        }

        It 'leaves out every project where dotnet isn''t there' {
            Mock Get-Command { $null } -ParameterFilter { $Name -eq 'dotnet' }
            (Invoke-DependencyScan -Parameters @{ Path = $repo }).Warnings | Should -Be 'nuget: dotnet is not on PATH'
        }
    }

    Context 'Python' {
        BeforeAll {
            $header = "# This file was autogenerated by uv via the following command:`n#    uv pip compile {0} -o {1}`n"
            $requirementsIn = @'
# The app's own.
flask>=3.0,<4
ruff<0.18  # lint
model @ https://example.com/model.whl
requests[socks] ~=2.31 ; python_version >= "3.8"
-c constraints.txt
missing-pin>=1
broken>=1
'@
            # Each package's releases as PyPI lists them: a version's files, each yanked or not
            # and with the Pythons it allows.
            $pypi = @{
                flask    = '{ "releases": { "3.0.0": [{}], "3.1.0": [], "3.1.2": [{"yanked": false}], "3.1.3": [{"yanked": true}], "3.2.0rc1": [{}], "4.0.0": [{}], "not a version": [{}] } }'
                ruff     = '{ "releases": { "0.17.5": [{}], "0.17.9": [{}], "0.18.0": [{}] } }'
                requests = '{ "releases": { "2.31.0": [{}], "2.32.3": [{"requires_python": ">=3.8"}], "3.0.0": [{"requires_python": ">=3.14"}] } }'
                alpha    = '{ "releases": { "1.0.0": [{}], "1.1.0": [{}], "1.1.5": [{}], "1.2.0": [{}] } }'
                beta     = '{ "releases": { "2.0.0": [{}], "2.0.1": [{}] } }'
                gamma    = '{ "releases": { "1.7": [{}], "1.7.post1": [{}], "1.8": [{}], "1.9.dev1": [{}] } }'
                delta    = '{ "releases": { "1.0": [{}], "2.0": [{}] } }'
                epsilon  = '{ "releases": { "1.0.0": [{}], "1.5.0": [{}], "2.0.0": [{}] } }'
                zeta     = '{ "releases": { "1.0": [{}], "1.0.post1": [{}], "1.0.post2": [{}], "2.0": [{}] } }'
                eta      = '{ "releases": { "1.0": [{}], "1.1a1": [{}], "1!0.5": [{}] } }'
            }
            $specifiers = @'
alpha!=1.1.*
beta===2.0.0
gamma>1.7
delta~=1
epsilon==1.*
zeta>=1.0,<=2.0,!=2.0
eta>=1
'@
        }

        BeforeEach {
            $repo = Initialize-Repo -File ([ordered]@{
                    'py/requirements.in'    = $requirementsIn
                    'py/requirements.txt'   = ($header -f 'requirements.in', 'requirements.txt') + "flask==3.0.0`n    # via -r requirements.in`nruff==0.17.5`nrequests==2.31.0`nbroken==1.0`n"
                    'py/dev.in'             = "-c requirements.txt`nruff<0.18`n"
                    'py/dev.txt'            = ($header -f 'dev.in', 'dev.txt') + "ruff==0.17.5`n"
                    'py/.python-version'    = "3.12`n"
                    'ml/requirements.in'    = "torch>=2`n"
                    'ml/requirements.txt'   = "# This file was autogenerated by pip-compile`ntorch==2.0.0`n"
                    'spec/requirements.in'  = $specifiers
                    'spec/requirements.txt' = ($header -f 'requirements.in', 'requirements.txt') + "alpha==1.0.0`nbeta==2.0.0`ngamma==1.7`ndelta==1.0`nepsilon==1.0.0`nzeta==1.0`neta==1.0`n"
                })
            $fake.PyPI = $pypi
            Mock Invoke-RestMethod {
                $name = [uri]::UnescapeDataString(("$Uri" -replace '^https://pypi\.org/pypi/', '' -replace '/json$', ''))
                if (-not $fake.PyPI.ContainsKey($name)) {
                    throw "404 Not Found: $name"
                }
                $fake.PyPI[$name] | ConvertFrom-Json
            } -ParameterFilter { "$Uri" -like 'https://pypi.org/pypi/*' }
        }

        It 'lists each named package''s newest release in its range, and the newest out of it' {
            $run = Invoke-DependencyScan -Parameters @{ Path = $repo; PassThru = $true }
            $run.Thrown | Should -BeNullOrEmpty -Because $run.Output
            @($run.Objects | Where-Object Directory -EQ 'py' | ForEach-Object { Format-Entry $_ }) | Should -Be @(
                'uv py ruff 0.17.5->0.17.9 patch in'
                'uv py ruff 0.17.5->0.18.0 minor out'
                'uv py flask 3.0.0->3.1.2 minor in'
                'uv py flask 3.0.0->4.0.0 major out'
                'uv py ruff 0.17.5->0.17.9 patch in'
                'uv py ruff 0.17.5->0.18.0 minor out'
                'uv py requests 2.31.0->2.32.3 minor in'
            )
            ($run.Objects | Where-Object Name -EQ 'flask')[0].Project | Should -Be 'py/requirements.in'
        }

        It 'reads each specifier as PEP 440 does' {
            $run = Invoke-DependencyScan -Parameters @{ Path = $repo; PassThru = $true }
            @($run.Objects | Where-Object Directory -EQ 'spec' | ForEach-Object { Format-Entry $_ }) | Should -Be @(
                'uv spec alpha 1.0.0->1.2.0 minor in'
                'uv spec beta 2.0.0->2.0.1 patch out'
                'uv spec gamma 1.7->1.8 minor in'
                'uv spec delta 1.0->2.0 major in'
                'uv spec epsilon 1.0.0->1.5.0 minor in'
                'uv spec epsilon 1.0.0->2.0.0 major out'
                'uv spec zeta 1.0->1.0.post2 patch in'
                'uv spec zeta 1.0->2.0 major out'
                'uv spec eta 1.0->1!0.5 patch in'
            )
        }

        It 'says what it left out, and counts a requirement pinned by URL apart' {
            $run = Invoke-DependencyScan -Parameters @{ Path = $repo }
            $run.Warnings | Should -Be @(
                'python (ml/requirements.in): ml/requirements.txt was not written by uv pip compile'
                'python (py/requirements.in): missing-pin is not pinned in py/requirements.txt; compile it again'
                'python (py/requirements.in): PyPI did not answer for broken'
            )
            $run.Lines | Should -Contain '1 Python requirement(s) pinned by URL, left out: they have no releases to compare, and move by hand.'
        }

        It 'raises each floor in its .in file, compiles every file again with the packages upgraded, a file another reads first, and fills .venv' {
            $null = New-Item -ItemType Directory -Path (Join-Path $repo 'py/.venv')
            $entries = @(
                [pscustomobject]@{ Ecosystem = 'uv'; Directory = 'py'; Name = 'flask'; Current = '3.0.0'; Target = '3.1.2'; Kind = 'minor'; InRange = $true; Project = 'py/requirements.in' }
                [pscustomobject]@{ Ecosystem = 'uv'; Directory = 'py'; Name = 'requests'; Current = '2.31.0'; Target = '2.32.3'; Kind = 'minor'; InRange = $true; Project = 'py/requirements.in' }
                [pscustomobject]@{ Ecosystem = 'uv'; Directory = 'py'; Name = 'ruff'; Current = '0.17.5'; Target = '0.17.9'; Kind = 'patch'; InRange = $true; Project = 'py/dev.in' }
            )
            $run = Invoke-DependencyScan -Parameters @{ Path = $repo; Update = $true; Entry = $entries }
            $run.Thrown | Should -BeNullOrEmpty -Because $run.Output
            $lines = @(Get-Content -LiteralPath (Join-Path $repo 'py/requirements.in'))
            $lines[1] | Should -Be 'flask>=3.1.2,<4'
            $lines[4] | Should -Be 'requests[socks] ~=2.32 ; python_version >= "3.8"'
            $lines[2] | Should -Be 'ruff<0.18  # lint'
            @($fake.Calls | Where-Object { $_ -like 'uv *' }) | Should -Be @(
                'uv pip compile --quiet requirements.in -o requirements.txt --upgrade-package flask --upgrade-package requests --upgrade-package ruff (in py)'
                'uv pip compile --quiet dev.in -o dev.txt --upgrade-package flask --upgrade-package requests --upgrade-package ruff (in py)'
                'uv pip install --quiet --require-hashes -r dev.txt (in py)'
            )
            $run.Hosted | Should -Contain '   uv pip compile requirements.in -o requirements.txt'
        }

        It 'stops when uv isn''t there to compile the files' {
            Mock Get-Command { $null } -ParameterFilter { $Name -eq 'uv' }
            $entry = [pscustomobject]@{ Ecosystem = 'uv'; Directory = 'py'; Name = 'flask'; Target = '3.1.2'; InRange = $true; Project = 'py/requirements.in' }
            (Invoke-DependencyScan -Parameters @{ Path = $repo; Update = $true; Entry = @($entry) }).Thrown | Should -BeExactly 'uv is not on PATH, so the Python requirements cannot be compiled again.'
        }

        It 'stops before raising a floor that no compiled file would take' {
            $entry = [pscustomobject]@{ Ecosystem = 'uv'; Directory = 'ml'; Name = 'torch'; Target = '2.1.0'; InRange = $true; Project = 'ml/requirements.in' }
            (Invoke-DependencyScan -Parameters @{ Path = $repo; Update = $true; Entry = @($entry) }).Thrown |
                Should -BeExactly "Found no file uv pip compile wrote beside ml/requirements.in in ml, so torch's floor was left as it is."
            Get-Content -LiteralPath (Join-Path $repo 'ml/requirements.in') | Should -Be 'torch>=2'
        }

        It 'stops when uv pip compile fails' {
            $fake.Uv = { $global:LASTEXITCODE = 1 }
            $entry = [pscustomobject]@{ Ecosystem = 'uv'; Directory = 'py'; Name = 'flask'; Target = '3.1.2'; InRange = $true; Project = 'py/requirements.in' }
            (Invoke-DependencyScan -Parameters @{ Path = $repo; Update = $true; Entry = @($entry) }).Thrown | Should -BeExactly 'uv pip compile failed for requirements.txt.'
        }

        It 'stops when two .in files read each other' {
            Add-ScratchFile -Repo $repo -File @{ 'py/requirements.in' = "-r dev.txt`nflask>=3.0`n" }
            $entry = [pscustomobject]@{ Ecosystem = 'uv'; Directory = 'py'; Name = 'flask'; Target = '3.1.2'; InRange = $true; Project = 'py/requirements.in' }
            (Invoke-DependencyScan -Parameters @{ Path = $repo; Update = $true; Entry = @($entry) }).Thrown | Should -BeExactly 'The .in files in py read each other in a circle.'
        }
    }

    Context 'GitHub Actions' {
        BeforeEach {
            $repo = Initialize-Repo -File @{
                '.github/workflows/ci.yml' = @'
jobs:
  build:
    steps:
      - uses: actions/checkout@v6
      - uses: "astral-sh/setup-uv@v7.1.0"
      - uses: actions/setup-node@v6 # current
      # - uses: actions/cache@v3
      - uses: github/codeql-action/init@v3
      - uses: owner/missing@v1
      - uses: owner/unversioned@v2
  docs:
    uses: jwill89/shared-tooling/.github/workflows/docs.yml@v1.0.0
'@
            }
            $releases = @{ 'actions/checkout' = 'v7.0.1'; 'astral-sh/setup-uv' = 'v7.2.0'; 'actions/setup-node' = 'v6.3.0'; 'github/codeql-action' = 'v4.1.0'; 'owner/unversioned' = 'latest' }
            $fake.Gh = {
                $action = $args[1] -replace '^repos/', '' -replace '/releases/latest$', ''
                if ($releases.ContainsKey($action)) { $global:LASTEXITCODE = 0; $releases[$action] } else { $global:LASTEXITCODE = 1 }
            }.GetNewClosure()
        }

        It 'lists a major tag''s next major and an exact pin''s latest release, never as in range' {
            $run = Invoke-DependencyScan -Parameters @{ Path = $repo; PassThru = $true }
            $run.Objects | ForEach-Object { Format-Entry $_ } | Should -Be @(
                'github-actions . actions/checkout v6->v7 major out'
                'github-actions . astral-sh/setup-uv v7.1.0->v7.2.0 minor out'
                'github-actions . github/codeql-action v3->v4 major out'
            )
            $run.Warnings | Should -Be "github-actions: gh couldn't read owner/missing's latest release"
            $fake.Calls -join "`n" | Should -Not -BeLikeExactly '*shared-tooling*'
            $fake.Calls -join "`n" | Should -Not -BeLikeExactly '*actions/cache*'
        }

        It 'takes none of them' {
            $run = Invoke-DependencyScan -Parameters @{ Path = $repo; Update = $true }
            $run.Lines | Should -Be 'Nothing in range to take.'
        }

        It 'lists an entry it is given of an ecosystem it never takes, as listed only' {
            $entry = [pscustomobject]@{ Ecosystem = 'github-actions'; Directory = '.'; Name = 'actions/checkout'; Current = 'v6'; Target = 'v7'; Kind = 'major'; InRange = $true; Project = '' }
            $run = Invoke-DependencyScan -Parameters @{ Path = $repo; Update = $true; Entry = @($entry) }
            $run.Hosted | Should -Be @('== github-actions (.): actions/checkout', '  github-actions updates are listed, never taken.')
        }

        It 'leaves them out where gh isn''t there' {
            Mock Get-Command { $null } -ParameterFilter { $Name -eq 'gh' }
            (Invoke-DependencyScan -Parameters @{ Path = $repo }).Warnings | Should -Be 'github-actions: gh is not on PATH'
        }
    }
}
