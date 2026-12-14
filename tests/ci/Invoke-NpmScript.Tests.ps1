#Requires -Version 7.4
# ci/Invoke-NpmScript.ps1, run in this process with the real npm and bash on a scratch project
# whose path holds a space and a letter outside ASCII; where either is missing the suite is
# skipped and CI's tests job, which has both, runs it. Scripts that must overlap prove it by
# waiting for each other: each writes a file, then waits for the other's, which a run one at
# a time would never see.

BeforeDiscovery {
    Import-Module (Join-Path $PSScriptRoot '../Scratch.psm1') -Force
    $missing = -not (Get-Command npm -ErrorAction SilentlyContinue) -or -not (Find-Bash)
}

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../Scratch.psm1') -Force
    $runner = Join-Path $PSScriptRoot '../../ci/Invoke-NpmScript.ps1'
    $scratch = Get-ScratchFolder -Name 'npm-script-test'
    $git = Enter-ScratchGit -Folder $scratch
    $names = 'CI_REPORT_DIR', 'RUNNER_TEMP', 'GITHUB_ACTIONS', 'GITHUB_STEP_SUMMARY', 'GITHUB_WORKSPACE', 'SCRIPT'
    $saved = Save-Environment -Name $names
    $bash = Find-Bash
    $project = Join-Path $scratch 'project'

    # Each script is `node step.mjs <name> [options]`: it logs its name and prints it, waits
    # for another script's file, prints a problem, or exits with a code.
    Add-ScratchFile -Repo $project -File ([ordered]@{
            'package.json' = ([ordered]@{
                    name    = 'app'
                    version = '1.0.0'
                    scripts = [ordered]@{
                        one           = 'node step.mjs one'
                        two           = 'node step.mjs two'
                        'meet:a'      = 'node step.mjs a --meet b'
                        'meet:b'      = 'node step.mjs b --meet a'
                        'fail:quick'  = 'node step.mjs quick --code 3'
                        'fail:slow'   = 'node step.mjs slow --wait --code 4'
                        'slow:passes' = 'node step.mjs passes --wait'
                    }
                } | ConvertTo-Json)
            'step.mjs'     = @'
import { appendFileSync, existsSync, writeFileSync } from 'node:fs'
const [name, ...rest] = process.argv.slice(2)
const option = (key) => (rest.includes(key) ? rest[rest.indexOf(key) + 1] : undefined)
const sleep = (ms) => new Promise((done) => setTimeout(done, ms))
console.log(`start ${name} caf\u00e9`)
writeFileSync(`${name}.here`, '')
if (option('--meet')) {
  const until = Date.now() + 30000
  while (!existsSync(`${option('--meet')}.here`)) {
    if (Date.now() > until) {
      console.log(`${name} never met ${option('--meet')}`)
      process.exit(9)
    }
    await sleep(20)
  }
}
if (rest.includes('--wait')) await sleep(1500)
appendFileSync('order.txt', `${name}\n`)
console.log(`end ${name}`)
if (option('--code')) {
  console.error(`src/app.ts:3:5: error: ${name} failed`)
  process.exit(Number(option('--code')))
}
'@
            'src/app.ts'   = "x`n"
        })

    # Runs the list in the project in this process; returns its exit code, every line it
    # printed, the error it stopped with, and the steps that ran to their end, in order.
    function Invoke-List {
        param([string] $Script)
        $lines = [System.Collections.Generic.List[string]]::new()
        $thrown = $null
        Set-Variable -Name LASTEXITCODE -Value 0 -Scope Global
        Push-Location -LiteralPath $project
        try {
            & $runner -Script $Script -Shell $bash *>&1 | ForEach-Object { "$_" -split "`r?`n" | ForEach-Object { $lines.Add($_) } }
        } catch {
            $thrown = "$_"
        } finally {
            Pop-Location
        }
        $order = Join-Path $project 'order.txt'
        [pscustomobject]@{
            Code   = $LASTEXITCODE
            Lines  = $lines.ToArray()
            Output = $lines -join "`n"
            Thrown = $thrown
            Ran    = @(if (Test-Path -LiteralPath $order) { Get-Content -LiteralPath $order })
        }
    }

    # The checks the report folder holds, by name.
    function Read-Check {
        @(Get-ChildItem -LiteralPath (Join-Path $env:CI_REPORT_DIR 'checks') -Filter '*.json' | ForEach-Object {
                Get-Content -Raw -LiteralPath $_.FullName | ConvertFrom-Json
            } | Sort-Object name)
    }
}

AfterAll {
    Restore-Environment -Saved $saved
    Exit-ScratchGit -Saved $git
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Invoke-NpmScript.ps1' -Skip:$missing {
    BeforeEach {
        foreach ($name in $names) {
            Write-EnvironmentVariable -Name $name -Value $null
        }
        $env:CI_REPORT_DIR = Join-Path $scratch "report $([guid]::NewGuid().ToString('N'))"
        $env:GITHUB_WORKSPACE = $project
        $env:GITHUB_STEP_SUMMARY = Join-Path $scratch "summary-$([guid]::NewGuid().ToString('N')).md"
        Remove-Item -Path (Join-Path $project '*.here'), (Join-Path $project 'order.txt') -ErrorAction SilentlyContinue
    }

    It 'runs the scripts one after another, in order, each as a check of its own' {
        $run = Invoke-List -Script "one`n  two "
        $run.Thrown | Should -BeNullOrEmpty -Because $run.Output
        $run.Code | Should -Be 0 -Because $run.Output
        $run.Ran | Should -Be @('one', 'two')
        $run.Lines | Should -Contain '::group::npm run one'
        $checks = Read-Check
        $checks.name | Should -Be @('npm run one', 'npm run two')
        $checks[0].variables.SCRIPT | Should -Be 'one'
    }

    It 'runs joined scripts at the same time, then the next' {
        $run = Invoke-List -Script 'meet:a+meet:b one'
        $run.Thrown | Should -BeNullOrEmpty -Because $run.Output
        $run.Code | Should -Be 0 -Because $run.Output
        $run.Ran | Should -HaveCount 3
        $run.Ran[-1] | Should -Be 'one'
        $checks = Read-Check
        $checks.name | Should -Be @('npm run meet:a', 'npm run meet:b', 'npm run one')
        $checks.variables.SCRIPT | Should -Be @('meet:a', 'meet:b', 'one')
        $checks.passed | Should -Not -Contain $false
    }

    It 'joins across spaces and lines around the +' {
        $run = Invoke-List -Script "meet:a +`n  meet:b"
        $run.Code | Should -Be 0 -Because $run.Output
        $run.Ran | Should -HaveCount 2
    }

    It 'prints each joined script''s output whole, in UTF-8, the first to end first' {
        $run = Invoke-List -Script 'slow:passes+one'
        $inside = @($run.Lines | Where-Object { $_ -match '^(::|start|end)' })
        $inside | Should -Be @(
            '::group::npm run one', "start one caf$([char]0xE9)", 'end one', '::endgroup::',
            '::group::npm run slow:passes', "start passes caf$([char]0xE9)", 'end passes', '::endgroup::'
        )
    }

    It 'lets the rest of a set finish when one fails, then stops with the first listed failure''s code' {
        $run = Invoke-List -Script 'fail:slow+fail:quick+slow:passes two'
        $run.Thrown | Should -BeNullOrEmpty
        $run.Code | Should -Be 4
        $run.Ran | Should -Contain 'passes'
        $run.Ran | Should -Not -Contain 'two'
        $checks = Read-Check
        $checks.name | Should -Be @('npm run fail:quick', 'npm run fail:slow', 'npm run slow:passes')
        $checks.exitCode | Should -Be @(3, 4, 0)
        $checks[0].findings[0].file | Should -Be 'src/app.ts'
    }

    It 'writes every failed script of a set to the job''s summary, leaving no file of its own' {
        $before = @(Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Filter 'summary-*.md')
        $null = Invoke-List -Script 'fail:slow+fail:quick'
        $summary = Get-Content -Raw -LiteralPath $env:GITHUB_STEP_SUMMARY
        $summary | Should -BeLikeExactly '*### Failed: npm run fail:quick*'
        $summary | Should -BeLikeExactly '*### Failed: npm run fail:slow*'
        @(Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Filter 'summary-*.md') | Should -HaveCount $before.Count
    }

    It 'stops at a failed script that runs alone' {
        $run = Invoke-List -Script 'fail:quick one'
        $run.Code | Should -Be 3
        $run.Ran | Should -Be 'quick'
    }

    It 'runs nothing for an empty list' {
        $run = Invoke-List -Script ''
        $run.Thrown | Should -BeNullOrEmpty
        $run.Code | Should -Be 0
        $run.Ran | Should -HaveCount 0
    }

    It 'stops on a + with nothing to join' {
        $run = Invoke-List -Script 'one+'
        $run.Thrown | Should -BeExactly "The scripts list has a + with no script on one side of it: 'one+'."
        $run.Ran | Should -HaveCount 0
    }
}
