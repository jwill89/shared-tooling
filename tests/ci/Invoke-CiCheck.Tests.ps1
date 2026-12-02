#Requires -Version 7.4
# ci/Invoke-CiCheck.ps1, run in this process as a workflow step runs it, on commands bash runs
# in a scratch repo whose path holds a space and a letter outside ASCII: on Windows the bash
# Git ships with, since the one first on PATH may be WSL's. Each case gives the check a report
# folder of its own (or none), and the runner's variables it reads are made up and put back
# after; its step summary is a scratch file. Each case checks the exit code, what it printed,
# and the check it recorded: its JSON, its log, the annotations and the summary.

BeforeDiscovery {
    Import-Module (Join-Path $PSScriptRoot '../Scratch.psm1') -Force
    $noBash = -not (Find-Bash)
}

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../Scratch.psm1') -Force
    $check = Join-Path $PSScriptRoot '../../ci/Invoke-CiCheck.ps1'
    $scratch = Get-ScratchFolder -Name 'ci-check-test'
    $git = Enter-ScratchGit -Folder $scratch
    $names = 'CI_REPORT_DIR', 'RUNNER_TEMP', 'GITHUB_ACTIONS', 'GITHUB_STEP_SUMMARY', 'GITHUB_WORKSPACE', 'VERSION', 'FLOOR',
    'SHARED', 'COVERPKG', 'SECRET_VALUE', 'MY_TOOL'
    $saved = Save-Environment -Name $names
    $console = [Console]::OutputEncoding
    $repo = Initialize-ScratchRepo -Path (Join-Path $scratch 'repo') -File ([ordered]@{
            'src/app.ts'      = "x`n"
            'src/app.py'      = "x`n"
            'web/src/App.vue' = "x`n"
        })

    $bash = Find-Bash

    # Runs a check in this process from the folder given (the repo's root by default);
    # returns its exit code, every line it printed, and the error it stopped with.
    function Invoke-Check {
        param([hashtable] $Parameters, [string] $In = $repo)
        $lines = [System.Collections.Generic.List[string]]::new()
        $thrown = $null
        Set-Variable -Name LASTEXITCODE -Value 0 -Scope Global
        $all = @{ Shell = $bash }
        foreach ($key in $Parameters.Keys) {
            $all[$key] = $Parameters[$key]
        }
        Push-Location -LiteralPath $In
        try {
            & $check @all *>&1 | ForEach-Object { $lines.Add("$_") }
        } catch {
            $thrown = "$_"
        } finally {
            Pop-Location
        }
        [pscustomobject]@{ Code = $LASTEXITCODE; Lines = $lines.ToArray(); Output = $lines -join "`n"; Thrown = $thrown }
    }

    # The checks a report folder holds, oldest first.
    function Read-Check {
        param([string] $Folder)
        @(Get-ChildItem -LiteralPath (Join-Path $Folder 'checks') -Filter '*.json' | Sort-Object Name | ForEach-Object {
                Get-Content -Raw -LiteralPath $_.FullName | ConvertFrom-Json
            })
    }
}

AfterAll {
    [Console]::OutputEncoding = $console
    Restore-Environment -Saved $saved
    Exit-ScratchGit -Saved $git
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Invoke-CiCheck.ps1' -Skip:$noBash {
    BeforeEach {
        foreach ($name in $names) {
            Write-EnvironmentVariable -Name $name -Value $null
        }
        $report = Join-Path $scratch "report $([guid]::NewGuid().ToString('N'))"
        $env:CI_REPORT_DIR = $report
        $env:GITHUB_WORKSPACE = $repo
        $env:GITHUB_STEP_SUMMARY = Join-Path $scratch "summary-$([guid]::NewGuid().ToString('N')).md"
    }

    It 'runs the command, prints its output, and records a check that passed' {
        $run = Invoke-Check -Parameters @{ Name = 'Say hello'; Command = 'echo hello' }
        $run.Thrown | Should -BeNullOrEmpty -Because $run.Output
        $run.Code | Should -Be 0
        $run.Lines | Should -Contain 'hello'
        $recorded = Read-Check -Folder $report
        $recorded | Should -HaveCount 1
        $recorded[0].name | Should -Be 'Say hello'
        $recorded[0].command | Should -Be 'echo hello'
        $recorded[0].directory | Should -Be '.'
        $recorded[0].passed | Should -BeTrue
        $recorded[0].exitCode | Should -Be 0
        $recorded[0].seconds -ge 0 | Should -BeTrue
        @($recorded[0].findings) | Should -HaveCount 0
        $recorded[0].log | Should -BeNullOrEmpty
        (Get-ChildItem -LiteralPath (Join-Path $report 'checks')).Name | Should -Be '001-say-hello.json'
        Test-Path -LiteralPath $env:GITHUB_STEP_SUMMARY | Should -BeFalse
    }

    It 'exits with a failed command''s code and records its findings, last lines and whole log' {
        $run = Invoke-Check -Parameters @{ Name = 'Lint'; Command = 'echo "src/app.ts:3:5: error: boom"; echo done; exit 3' }
        $run.Code | Should -Be 3
        $recorded = (Read-Check -Folder $report)[0]
        $recorded.passed | Should -BeFalse
        $recorded.exitCode | Should -Be 3
        $recorded.findings | Should -HaveCount 1
        "$($recorded.findings[0].file):$($recorded.findings[0].line):$($recorded.findings[0].column) $($recorded.findings[0].severity) $($recorded.findings[0].message)" |
            Should -Be 'src/app.ts:3:5 error boom'
        $recorded.excerpt | Should -Be @('src/app.ts:3:5: error: boom', 'done')
        $recorded.log | Should -Be 'logs/001-lint.log'
        Get-Content -LiteralPath (Join-Path $report $recorded.log) | Should -Be @('src/app.ts:3:5: error: boom', 'done')
    }

    It 'writes a failed check to the job''s summary' {
        $null = Invoke-Check -Parameters @{ Name = 'Lint'; Command = 'echo "src/app.ts:3:5: error: boom"; exit 1' }
        $summary = Get-Content -Raw -LiteralPath $env:GITHUB_STEP_SUMMARY
        $summary | Should -BeLikeExactly '### Failed: Lint*'
        $summary | Should -BeLikeExactly '*src/app.ts:3:5*boom*'
    }

    It 'marks each problem on its line in a runner, the check''s name escaped as the title' {
        $env:GITHUB_ACTIONS = 'true'
        $run = Invoke-Check -Parameters @{ Name = 'Lint: web, strict'; Command = 'echo "src/app.ts:3:5: error: boom 100%"; echo "src/app.py:7: warning: careful"; exit 1' }
        $run.Lines | Should -Contain '::error file=src/app.ts,line=3,col=5,title=Lint%3A web%2C strict::boom 100%25'
        $run.Lines | Should -Contain '::warning file=src/app.py,line=7,title=Lint%3A web%2C strict::careful'
    }

    It 'marks a failure that names no file once, on the check' {
        $env:GITHUB_ACTIONS = 'true'
        $run = Invoke-Check -Parameters @{ Name = 'build'; Command = 'echo "no file here"; exit 2' }
        $run.Code | Should -Be 2
        $run.Lines | Should -Contain "::error title=build::build failed with exit code 2; the job's summary and the CI report have its last lines of output."
    }

    It 'marks ten problems at most, the limit a step has' {
        $env:GITHUB_ACTIONS = 'true'
        $run = Invoke-Check -Parameters @{ Name = 'many'; Command = 'for i in $(seq 1 12); do echo "src/app.ts:$i:1: error: problem $i"; done; exit 1' }
        @($run.Lines | Where-Object { $_ -like '::error file=*' }) | Should -HaveCount 10
        @((Read-Check -Folder $report)[0].findings) | Should -HaveCount 12
    }

    It 'leaves a problem the tool marked itself, and a notice, unmarked' {
        $env:GITHUB_ACTIONS = 'true'
        $run = Invoke-Check -Parameters @{ Name = 'tool'; Command = 'echo "::warning file=src/app.ts,line=2::from the tool"; echo "src/app.py:9: note: see the docs"; exit 1' }
        @($run.Lines | Where-Object { $_ -like '::warning file=src/app.ts*' }) | Should -HaveCount 1
        @($run.Lines | Where-Object { $_ -like '::notice*' -or $_ -like '::error*' }) | Should -HaveCount 0
        @((Read-Check -Folder $report)[0].findings) | Should -HaveCount 2
    }

    It 'marks nothing outside a runner' {
        $run = Invoke-Check -Parameters @{ Name = 'Lint'; Command = 'echo "src/app.ts:3:5: error: boom"; exit 1' }
        @($run.Lines | Where-Object { $_ -like '::*' }) | Should -HaveCount 0
    }

    It 'hides a URL''s user and password in what it prints and records' {
        $run = Invoke-Check -Parameters @{ Name = 'clone'; Command = 'echo "fatal: https://x-access-token:abc123@github.com/owner/app.git"; true https://u:p@example.com; exit 1' }
        $run.Lines | Should -Contain 'fatal: https://***@github.com/owner/app.git'
        $run.Output | Should -Not -BeLikeExactly '*abc123*'
        $recorded = (Read-Check -Folder $report)[0]
        $recorded.command | Should -BeLikeExactly '*true https://***@example.com; exit 1'
        Get-Content -Raw -LiteralPath (Join-Path $report $recorded.log) | Should -Not -BeLikeExactly '*abc123*'
    }

    It 'records the values of the listed variables the command names, and of -Variable''s, and no others' {
        $env:VERSION = '1.2.3'
        $env:FLOOR = '40'
        $env:SHARED = 'https://user:pass@example.com/shared'
        $env:SECRET_VALUE = 'hunter2'
        $env:MY_TOOL = 'tool'
        $null = Invoke-Check -Parameters @{ Name = 'vars'; Command = 'echo "$VERSION ${FLOOR} $SHARED $COVERPKG $SECRET_VALUE $MY_TOOL $VERSION"'; Variable = 'MY_TOOL' }
        $variables = (Read-Check -Folder $report)[0].variables
        $variables.PSObject.Properties.Name | Should -Be @('VERSION', 'FLOOR', 'SHARED', 'MY_TOOL')
        $variables.VERSION | Should -Be '1.2.3'
        $variables.FLOOR | Should -Be '40'
        $variables.SHARED | Should -Be 'https://***@example.com/shared'
        $variables.MY_TOOL | Should -Be 'tool'
    }

    It 'folds the output into a group in the log with -Group' {
        $run = Invoke-Check -Parameters @{ Name = 'grouped'; Command = 'echo inside'; Group = $true }
        $run.Lines | Should -Be @('::group::grouped', 'inside', '::endgroup::')
    }

    It 'records what the command writes to stderr as output, not as an error of its own' {
        $run = Invoke-Check -Parameters @{ Name = 'stderr'; Command = 'echo to-stderr >&2; exit 1' }
        $run.Thrown | Should -BeNullOrEmpty
        $run.Code | Should -Be 1
        $run.Lines | Should -Contain 'to-stderr'
        Get-Content -LiteralPath (Join-Path $report 'logs/001-stderr.log') | Should -Be 'to-stderr'
    }

    It 'fails a pipeline when any command in it fails' {
        (Invoke-Check -Parameters @{ Name = 'pipe'; Command = 'false | cat' }).Code | Should -Be 1
    }

    It 'reads the command''s output as UTF-8, whatever the console''s code page' {
        if ($IsWindows) {
            [Console]::OutputEncoding = [Text.Encoding]::GetEncoding(437)
        }
        try {
            $run = Invoke-Check -Parameters @{ Name = 'utf8'; Command = 'printf "caf\303\251\n"; exit 1' }
        } finally {
            [Console]::OutputEncoding = $console
        }
        $run.Lines | Should -Contain "caf$([char]0xE9)"
        Get-Content -LiteralPath (Join-Path $report 'logs/001-utf8.log') -Encoding utf8 | Should -Be "caf$([char]0xE9)"
    }

    It 'keeps the last 20000 lines of a longer output in the log' {
        $null = Invoke-Check -Parameters @{ Name = 'long'; Command = 'seq 1 20005; exit 1' }
        $log = Get-Content -LiteralPath (Join-Path $report 'logs/001-long.log')
        $log | Should -HaveCount 20000
        $log[0] | Should -Be '6'
        $log[-1] | Should -Be '20005'
        (Read-Check -Folder $report)[0].excerpt | Should -HaveCount 60
    }

    It 'numbers each check in the folder in turn' {
        $null = Invoke-Check -Parameters @{ Name = 'First one'; Command = 'true' }
        $null = Invoke-Check -Parameters @{ Name = 'Second one'; Command = 'true' }
        (Get-ChildItem -LiteralPath (Join-Path $report 'checks') | Sort-Object Name).Name | Should -Be @('001-first-one.json', '002-second-one.json')
    }

    It 'records the folder the check ran in, from the workspace''s root' {
        $null = Invoke-Check -Parameters @{ Name = 'web'; Command = 'echo "src/App.vue:2:1: error: in web"; exit 1' } -In (Join-Path $repo 'web')
        $recorded = (Read-Check -Folder $report)[0]
        $recorded.directory | Should -Be 'web'
        $recorded.findings[0].file | Should -Be 'web/src/App.vue'
    }

    It 'finds the repo''s root with git outside a runner''s workspace' {
        Write-EnvironmentVariable -Name GITHUB_WORKSPACE -Value $null
        $null = Invoke-Check -Parameters @{ Name = 'web'; Command = 'true' } -In (Join-Path $repo 'web')
        (Read-Check -Folder $report)[0].directory | Should -Be 'web'
    }

    It 'records in ci-report in the runner''s temp folder' {
        Write-EnvironmentVariable -Name CI_REPORT_DIR -Value $null
        $env:RUNNER_TEMP = Join-Path $scratch "temp $([guid]::NewGuid().ToString('N'))"
        $null = Invoke-Check -Parameters @{ Name = 'temp'; Command = 'true' }
        Read-Check -Folder (Join-Path $env:RUNNER_TEMP 'ci-report') | Should -HaveCount 1
    }

    It 'just runs the command where there is no report folder' {
        Write-EnvironmentVariable -Name CI_REPORT_DIR -Value $null
        $run = Invoke-Check -Parameters @{ Name = 'bare'; Command = 'echo bare; exit 4' }
        $run.Code | Should -Be 4
        $run.Lines | Should -Be 'bare'
        Test-Path -LiteralPath $report | Should -BeFalse
    }

    It 'records nothing when given an empty report folder, even in a runner' {
        $run = Invoke-Check -Parameters @{ Name = 'none'; Command = 'exit 5'; ReportDirectory = '' }
        $run.Code | Should -Be 5
        Test-Path -LiteralPath $report | Should -BeFalse
    }

    It 'warns when it can''t record the check, and still exits with the command''s code' {
        $blocked = Join-Path $scratch "a file $([guid]::NewGuid().ToString('N'))"
        Set-Content -LiteralPath $blocked -Value 'in the way'
        $run = Invoke-Check -Parameters @{ Name = 'blocked'; Command = 'exit 6'; ReportDirectory = $blocked }
        $run.Thrown | Should -BeNullOrEmpty
        $run.Code | Should -Be 6
        $run.Output | Should -BeLikeExactly '*The CI report missed this check: *'
    }

    It 'stops with PowerShell''s own error when its shell can''t start' {
        $run = Invoke-Check -Parameters @{ Name = 'no shell'; Command = 'true'; Shell = 'no-such-shell' }
        $run.Thrown | Should -BeLikeExactly "*'no-such-shell' is not recognized*"
    }
}
