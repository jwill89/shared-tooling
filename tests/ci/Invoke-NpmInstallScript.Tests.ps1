#Requires -Version 7.6
# ci/Invoke-NpmInstallScript.ps1, run in this process with the real npm on scratch projects
# whose path holds a space and a letter outside ASCII, so it needs Node; where npm isn't on
# PATH (WSL Ubuntu here) the suite is skipped and CI's tests job, which sets Node up, runs it.
# Each project's node_modules is written by hand as npm ci --ignore-scripts would leave it,
# nothing fetched: dependencies with install scripts, one without, one nested under another,
# and one linked from a folder of the project's own (file:), with a lockfile that says which
# have install scripts, package.json's allowScripts approving each, and an .npmrc that makes
# npm strict about them. Every script, the project's and its dependencies', writes its
# package's name and lifecycle event to order.txt, so each case reads what ran and in which
# order.

BeforeDiscovery {
    $noNpm = -not (Get-Command npm -ErrorAction SilentlyContinue)
}

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../Scratch.psm1') -Force
    $install = Join-Path $PSScriptRoot '../../ci/Invoke-NpmInstallScript.ps1'
    $scratch = Get-ScratchFolder -Name 'npm-install-script-test'
    $null = New-Item -ItemType Directory -Path $scratch
    # Appends the running package's name and lifecycle event to order.txt in the project.
    $log = 'node -e "require(''fs'').appendFileSync(require(''path'').join(process.env.INIT_CWD, ''order.txt''), process.env.npm_package_name + '' '' + process.env.npm_lifecycle_event + ''\n'')"'
    $lifecycles = 'preinstall', 'install', 'postinstall', 'prepublish', 'preprepare', 'prepare', 'postprepare'

    # Writes an object as a JSON file, its folder made first.
    function Write-Json {
        param([string] $Path, [object] $Value)
        $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Path)
        $Value | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $Path -Encoding utf8NoBOM
    }

    # A project as npm ci --ignore-scripts leaves it. -Scripts are package.json's own;
    # -Failing names a dependency whose install script fails; -Allow replaces the
    # allowScripts that approves every dependency's; -NoNpmrc leaves the .npmrc out.
    function Initialize-Project {
        param([hashtable] $Scripts = @{}, [switch] $NoDependencyScripts, [string] $Failing, [switch] $NoPackages, [System.Collections.IDictionary] $Allow, [switch] $NoNpmrc)
        $folder = Join-Path $scratch ([guid]::NewGuid().ToString('N').Substring(0, 8))
        $dependencies = [ordered]@{ 'dep-a' = '1.0.0'; '@scope/b' = '1.0.0'; 'dep-c' = '1.0.0'; tool = 'file:packages/tool' }
        # Each registry dependency by name, not pinned to a version, since npm matches a pin
        # only against a package whose registry download it recorded, and these were written
        # by hand; the linked one by its path.
        if (-not $Allow) { $Allow = [ordered]@{ 'dep-a' = $true; nested = $true; '@scope/b' = $true; 'file:packages/tool' = $true } }
        Write-Json -Path (Join-Path $folder 'package.json') -Value ([ordered]@{ name = 'app'; version = '1.0.0'; dependencies = $dependencies; scripts = $Scripts; allowScripts = $Allow })
        if (-not $NoNpmrc) {
            Set-Content -LiteralPath (Join-Path $folder '.npmrc') -Value "strict-allow-scripts=true`nmin-release-age=3" -Encoding utf8NoBOM
        }
        # Each dependency's install script: the one -Failing names exits 3, the rest log.
        $script = @{}
        foreach ($name in 'dep-a', 'nested', '@scope/b', 'tool') {
            $script[$name] = if ($name -eq $Failing) { 'node -e "process.exit(3)"' } else { $log }
        }
        Write-Json -Path (Join-Path $folder 'node_modules/dep-a/package.json') -Value @{ name = 'dep-a'; version = '1.0.0'; dependencies = @{ nested = '1.0.0' }; scripts = @{ install = $script['dep-a'] } }
        Write-Json -Path (Join-Path $folder 'node_modules/dep-a/node_modules/nested/package.json') -Value @{ name = 'nested'; version = '1.0.0'; scripts = @{ postinstall = $script['nested'] } }
        Write-Json -Path (Join-Path $folder 'node_modules/@scope/b/package.json') -Value @{ name = '@scope/b'; version = '1.0.0'; scripts = @{ preinstall = $script['@scope/b'] } }
        Write-Json -Path (Join-Path $folder 'node_modules/dep-c/package.json') -Value @{ name = 'dep-c'; version = '1.0.0' }
        Write-Json -Path (Join-Path $folder 'packages/tool/package.json') -Value @{ name = 'tool'; version = '1.0.0'; scripts = @{ postinstall = $script['tool'] } }
        $type = if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }
        $null = New-Item -ItemType $type -Path (Join-Path $folder 'node_modules/tool') -Target (Join-Path $folder 'packages/tool')

        $has = -not $NoDependencyScripts
        $packages = [ordered]@{
            ''                                       = [ordered]@{ name = 'app'; version = '1.0.0'; hasInstallScript = $true; dependencies = $dependencies }
            'node_modules/dep-a'                     = [ordered]@{ version = '1.0.0'; dependencies = @{ nested = '1.0.0' }; hasInstallScript = $has }
            'node_modules/dep-a/node_modules/nested' = [ordered]@{ version = '1.0.0'; hasInstallScript = $has }
            'node_modules/@scope/b'                  = [ordered]@{ version = '1.0.0'; hasInstallScript = $has }
            'node_modules/dep-c'                     = [ordered]@{ version = '1.0.0' }
            'node_modules/tool'                      = [ordered]@{ resolved = 'packages/tool'; link = $true }
            'packages/tool'                          = [ordered]@{ version = '1.0.0'; hasInstallScript = $has }
        }
        $lock = [ordered]@{ name = 'app'; version = '1.0.0'; lockfileVersion = 3; requires = $true }
        if ($NoPackages) {
            $lock.lockfileVersion = 1
            $lock.dependencies = @{ 'dep-a' = @{ version = '1.0.0' } }
        } else {
            $lock.packages = $packages
        }
        Write-Json -Path (Join-Path $folder 'package-lock.json') -Value $lock
        $folder
    }

    # Runs the script in the project in this process; returns every line it printed, the
    # error it stopped with, and what ran, in order.
    function Invoke-Install {
        param([string] $Project)
        $lines = [System.Collections.Generic.List[string]]::new()
        $thrown = $null
        Push-Location -LiteralPath $Project
        try {
            & $install *>&1 | ForEach-Object { $lines.Add("$_") }
        } catch {
            $thrown = "$_"
        } finally {
            Pop-Location
        }
        $order = Join-Path $Project 'order.txt'
        [pscustomobject]@{
            Output = $lines -join "`n"
            Thrown = $thrown
            Ran    = @(if (Test-Path -LiteralPath $order) { Get-Content -LiteralPath $order })
        }
    }

    # Every lifecycle script the project could have, each logging itself, and one that isn't.
    $allScripts = [ordered]@{ build = $log; test = $log }
    foreach ($name in $lifecycles) {
        $allScripts[$name] = $log
    }
}

AfterAll {
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Invoke-NpmInstallScript.ps1' -Skip:$noNpm {
    It 'runs every dependency''s install scripts first, then each of the project''s own once, in npm ci''s order' {
        $run = Invoke-Install -Project (Initialize-Project -Scripts $allScripts)
        $run.Thrown | Should -BeNullOrEmpty -Because $run.Output
        $dependencies = @($run.Ran | Select-Object -First 4)
        $dependencies | Sort-Object | Should -Be @('@scope/b preinstall', 'dep-a install', 'nested postinstall', 'tool postinstall')
        @($run.Ran | Select-Object -Skip 4) | Should -Be @($lifecycles | ForEach-Object { "app $_" })
    }

    It 'names each dependency with install scripts once, nested and linked ones by their own names' {
        $run = Invoke-Install -Project (Initialize-Project)
        $run.Output | Should -BeLikeExactly '*of the 4 dependencies that have them: @scope/b, dep-a, nested, tool*'
        $run.Ran | Should -Not -Contain 'dep-c install'
    }

    It 'rebuilds no dependency when the lockfile marks none with install scripts' {
        $run = Invoke-Install -Project (Initialize-Project -NoDependencyScripts -Scripts @{ prepare = $log })
        $run.Thrown | Should -BeNullOrEmpty -Because $run.Output
        $run.Output | Should -Not -BeLikeExactly '*Running the install scripts*'
        $run.Ran | Should -Be 'app prepare'
    }

    It 'runs nothing of the project''s own when package.json has no scripts' {
        $run = Invoke-Install -Project (Initialize-Project -NoDependencyScripts)
        $run.Thrown | Should -BeNullOrEmpty -Because $run.Output
        $run.Ran | Should -HaveCount 0
    }

    It 'stops on a lockfile with no packages section, saying how to write one' {
        $run = Invoke-Install -Project (Initialize-Project -NoPackages)
        $run.Thrown | Should -BeExactly 'package-lock.json has no packages section, which npm 7 and later write; run npm install with a current npm and commit the lockfile.'
        $run.Ran | Should -HaveCount 0
    }

    It 'stops when a dependency''s install script fails, before the project''s own run' {
        $run = Invoke-Install -Project (Initialize-Project -Failing 'dep-a' -Scripts @{ postinstall = $log })
        $run.Thrown | Should -BeLikeExactly 'npm rebuild failed (exit *): *'
        $run.Ran | Should -Not -Contain 'app postinstall'
    }

    It 'passes over a dependency allowScripts denies, and runs the rest' {
        $run = Invoke-Install -Project (Initialize-Project -Allow ([ordered]@{ 'dep-a' = $false; nested = $true; '@scope/b' = $true; 'file:packages/tool' = $true }))
        $run.Thrown | Should -BeNullOrEmpty -Because $run.Output
        $run.Ran | Sort-Object | Should -Be @('@scope/b preinstall', 'nested postinstall', 'tool postinstall')
    }

    It 'stops before any script runs when allowScripts neither approves nor denies one, saying where to settle it' {
        $run = Invoke-Install -Project (Initialize-Project -Allow ([ordered]@{ 'dep-a' = $true; '@scope/b' = $true; 'file:packages/tool' = $true }) -Scripts @{ postinstall = $log })
        $run.Thrown | Should -BeLikeExactly "npm rebuild failed (exit *): a dependency's install script failed, or isn't in package.json's allowScripts (npm install-scripts approve or deny)."
        $run.Output | Should -BeLikeExactly '*nested@1.0.0*'
        $run.Ran | Should -HaveCount 0
    }

    It 'stops before any script runs when the .npmrc doesn''t make npm strict and hold it to a wait' {
        $run = Invoke-Install -Project (Initialize-Project -NoNpmrc -Scripts @{ postinstall = $log })
        $run.Thrown | Should -BeLikeExactly "The front end's .npmrc gives strict-allow-scripts=false and min-release-age=*: set strict-allow-scripts=true and min-release-age=3 there (standards/packages.md)."
        $run.Ran | Should -HaveCount 0
    }

    It 'stops when one of the project''s scripts fails, naming it and its exit code' {
        $run = Invoke-Install -Project (Initialize-Project -NoDependencyScripts -Scripts ([ordered]@{ install = 'node -e "process.exit(3)"'; prepare = $log }))
        $run.Thrown | Should -BeExactly "The project's install script failed (exit 3)."
        $run.Ran | Should -HaveCount 0
    }
}
