#!/usr/bin/env pwsh
#Requires -Version 7.4

<#
.SYNOPSIS
    Runs a repo's Pester suites (every *.Tests.ps1 it tracks or has added), and with a floor
    holds them to it: the share of the repo's PowerShell code they run.

.DESCRIPTION
    The one way every repo runs its PowerShell tests: `task shared:test:pwsh` locally and the
    shared pwsh.yml workflow in CI both run this, so the two can't drift. The suites are the
    *.Tests.ps1 files git tracks, or would add (new and not ignored), so a suite written but
    not yet added still runs, an ignored file never does, and the shared-tooling submodule's
    own suites are left to its CI. A repo with none passes, saying so, unless a floor is set.

    Pester runs at the version given, which must be installed: it never falls back to another,
    so a run here and one in CI use the same Pester. -Tag and -ExcludeTag pick the suites by
    their Describe or It tags, as a CI job that can run only some of them needs.

    With -CoverageFloor, Pester counts the commands the suites run in every PowerShell code
    file the repo has (.ps1 and .psm1, less the suites and anything under a tests folder, which
    hold the suites' helpers), and the run fails below the floor. Only code run in this process
    counts: a script a suite starts in a pwsh of its own counts nothing.

.PARAMETER Path
    The repo whose suites run. Defaults to the current folder.

.PARAMETER PesterVersion
    The Pester version to import, as pwsh.yml's input and the shared task pass it; without it,
    the newest Pester 5 installed.

.PARAMETER Tag
    Run only the suites, or tests, with one of these tags.

.PARAMETER ExcludeTag
    Leave out the suites, or tests, with one of these tags.

.PARAMETER CoverageFloor
    The lowest share of the repo's PowerShell commands the suites may run, in percent.

.PARAMETER Output
    How much Pester prints: Normal (each failure and the totals) by default, or Detailed (each
    test), Diagnostic, Minimal or None.

.EXAMPLE
    pwsh shared/test/pwsh/Invoke-PesterSuite.ps1 -PesterVersion 5.9.1 -CoverageFloor 40
#>
[CmdletBinding()]
param(
    [string] $Path = '.',

    [string] $PesterVersion,

    [string[]] $Tag = @(),

    [string[]] $ExcludeTag = @(),

    [ValidateRange(0, 100)]
    [double] $CoverageFloor = -1,

    [ValidateSet('None', 'Minimal', 'Normal', 'Detailed', 'Diagnostic')]
    [string] $Output = 'Normal'
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
Import-Module (Join-Path $PSScriptRoot '../../repo/Utf8Output.psm1') -Force

# Pester's pinned version, or with none given the newest Pester 5; Windows PowerShell's
# bundled Pester 3 is never taken.
$installed = @(Get-Module -ListAvailable Pester | Where-Object { $_.Version.Major -eq 5 })
if ($PesterVersion) {
    if (-not ($installed | Where-Object { "$($_.Version)" -eq $PesterVersion })) {
        throw "Pester $PesterVersion is not installed: Install-PSResource Pester -Version $PesterVersion -Scope CurrentUser"
    }
    Import-Module Pester -RequiredVersion $PesterVersion
} elseif ($installed) {
    Import-Module ($installed | Sort-Object Version -Descending | Select-Object -First 1).Path
} else {
    throw 'Pester 5 is not installed: Install-PSResource Pester -Version 5.9.1 -Scope CurrentUser'
}
$floor = $PSBoundParameters.ContainsKey('CoverageFloor')

Push-Location -LiteralPath $Path
try {
    $root = (Get-Location).Path
    # What git tracks, or would add: new files included, ignored ones never, and a tracked
    # file deleted but not yet committed left out.
    $files = @(Get-GitOutput -Argument ls-files, '--cached', '--others', '--exclude-standard', '--', '*.ps1', '*.psm1' |
            Select-Object -Unique | Where-Object { Test-Path -LiteralPath $_ })
    $suites = @($files | Where-Object { $_ -like '*.Tests.ps1' } | ForEach-Object { Join-Path $root $_ })
    $code = @($files | Where-Object { $_ -notlike '*.Tests.ps1' -and "/$_" -notmatch '/tests/' } | ForEach-Object { Join-Path $root $_ })
    if (-not $suites) {
        if ($floor) { throw "No Pester suites (*.Tests.ps1) to hold to the $CoverageFloor% floor." }
        Write-Output 'No Pester suites (*.Tests.ps1); nothing to run.'
        exit 0
    }

    $config = New-PesterConfiguration
    $config.Run.Path = $suites
    $config.Run.PassThru = $true
    $config.Run.Exit = $false
    $config.Output.Verbosity = $Output
    if ($Tag) { $config.Filter.Tag = $Tag }
    if ($ExcludeTag) { $config.Filter.ExcludeTag = $ExcludeTag }
    $report = $null
    if ($floor) {
        $report = Join-Path ([IO.Path]::GetTempPath()) ('pester-coverage-{0}.xml' -f [guid]::NewGuid())
        $config.CodeCoverage.Enabled = $true
        $config.CodeCoverage.Path = $code
        # The profiler's tracer, many times faster than a breakpoint on every command.
        $config.CodeCoverage.UseBreakpoints = $false
        $config.CodeCoverage.OutputPath = $report
        $config.CodeCoverage.CoveragePercentTarget = $CoverageFloor
    }
    try {
        $result = Invoke-Pester -Configuration $config
    } finally {
        if ($report) { Remove-Item -LiteralPath $report -Force -ErrorAction SilentlyContinue }
    }
} finally {
    Pop-Location
}

$failed = $result.FailedCount -gt 0 -or $result.FailedBlocksCount -gt 0 -or $result.FailedContainersCount -gt 0
if ($floor) {
    $coverage = $result.CodeCoverage
    $percent = [math]::Round($coverage.CoveragePercent, 2)
    Write-Output ('Coverage: {0}% of {1} commands in {2} files; the floor is {3}%.' -f $percent, $coverage.CommandsAnalyzedCount, $code.Count, $CoverageFloor)
    if ($percent -lt $CoverageFloor) {
        Write-Output "Coverage is under the floor: add tests for the code this change left untested, never lower the floor."
        $failed = $true
    }
}
if ($failed) {
    exit 1
}
