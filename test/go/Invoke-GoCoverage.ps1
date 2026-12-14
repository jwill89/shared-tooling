#!/usr/bin/env pwsh
#Requires -Version 7.4

<#
.SYNOPSIS
    Runs a Go module's tests with a coverage profile, then holds them to the module's floor,
    as go.yml does in CI.

.DESCRIPTION
    What `task shared:go:coverage` runs, so `task check` fails below the floor before CI
    does. The test run is CI's, without the race detector unless -Race is given, since
    that needs cgo and a C compiler; coverage counts the same either way:

        go test -shuffle=on -covermode=atomic [-coverpkg=...] -coverprofile=<temp> ./...

    Under the race detector, a package -RaceExcept names is tested apart from the rest:
    every test of it without the detector, then those its line names once more with it. A
    package whose tests do one thing at a time has no race to find, and code such as a
    pure-Go database driver runs many times slower under the detector. Every test of every
    other package runs under it. All the runs are made even when one fails.

    Then Test-CoverageFloor.ps1 reads the profile, every run's together, with the same floor
    and exclusions the module's CI passes to go.yml, and the profile is removed.

.PARAMETER Path
    The Go module's folder; the current folder unless given.

.PARAMETER Floor
    The lowest statement coverage allowed, in percent: go.yml's coverage-floor.

.PARAMETER Exclude
    Regular expressions, as go.yml's coverage-exclude: each value may hold several, one
    per line.

.PARAMETER CoverPkg
    go test's -coverpkg, as go.yml's coverpkg; empty counts each package's own tests.

.PARAMETER Race
    Run the tests under the race detector, as CI does.

.PARAMETER RaceExcept
    The packages -Race leaves out, as go.yml's race-except: each value may hold several, one
    per line, a package's path from the module's folder and then go test's -run pattern for
    its tests that stay under the detector, those that do several things at once. A line
    with no pattern leaves the whole package out; one that starts with # is a comment. A
    path that isn't one package of the module, or a pattern that matches no test, fails, so
    a rename can't quietly leave a test unchecked. Without -Race it changes nothing.

.EXAMPLE
    task shared:go:coverage DIR=backend FLOOR=62.5 EXCLUDE=/internal/db/

.EXAMPLE
    pwsh shared/test/go/Invoke-GoCoverage.ps1 -Path backend -Floor 62.5 -Exclude '/internal/db/' -CoverPkg './...'

.EXAMPLE
    pwsh shared/test/go/Invoke-GoCoverage.ps1 -Floor 60 -Race -RaceExcept './internal/db TestTwoWriters|TestWriterAndReader'
#>
[CmdletBinding()]
param(
    [string] $Path = '.',

    [Parameter(Mandatory)]
    [double] $Floor,

    [string[]] $Exclude = @(),

    [string] $CoverPkg,

    [switch] $Race,

    [string[]] $RaceExcept = @()
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

Import-Module (Join-Path $PSScriptRoot '../../repo/Utf8Output.psm1') -Force

function Exit-Run {
    param([string] $Text)
    Write-Error $Text -ErrorAction Continue
    exit 1
}

function Get-GoPackage {
    # The import path of each package the pattern names, in the current module; none when go
    # can't list them, which its own error, left in the log, explains.
    param([string] $Pattern)
    $packages = @(Invoke-Utf8Output -ArgumentList $Pattern -ScriptBlock { param($Name) go list $Name })
    if ($LASTEXITCODE -eq 0) { $packages }
}

function Invoke-GoTest {
    # go test on the packages, under the race detector or not, its coverage added to the
    # profile; returns whether the tests passed.
    param([string[]] $Package, [switch] $Race)
    $part = "$profilePath.part"
    $testArgs = @('test')
    if ($Race) { $testArgs += '-race' }
    $testArgs += '-shuffle=on', '-covermode=atomic'
    $testArgs += $counted + "-coverprofile=$part" + $Package
    Invoke-Utf8Output { go @testArgs } | ForEach-Object { Write-Host $_ }
    $passed = $LASTEXITCODE -eq 0
    if (Test-Path -LiteralPath $part) {
        # Each profile starts with its mode line, which the whole holds once.
        $skip = if (Test-Path -LiteralPath $profilePath) { 1 } else { 0 }
        Get-Content -LiteralPath $part | Select-Object -Skip $skip | Add-Content -LiteralPath $profilePath
        Remove-Item -LiteralPath $part
    }
    $passed
}

$patterns = @($Exclude | ForEach-Object { $_ -split "`n" } | ForEach-Object Trim | Where-Object { $_ })
$exceptions = @(if ($Race) { $RaceExcept | ForEach-Object { $_ -split "`n" } | ForEach-Object Trim | Where-Object { $_ -and -not $_.StartsWith('#') } })
$counted = @(if ($CoverPkg) { "-coverpkg=$CoverPkg" })
$profilePath = Join-Path ([System.IO.Path]::GetTempPath()) ('coverage-{0}.out' -f [guid]::NewGuid())

Push-Location -LiteralPath $Path
try {
    if (-not $exceptions) {
        $passed = Invoke-GoTest -Package './...' -Race:$Race
    } else {
        $all = @(Get-GoPackage -Pattern './...')
        if (-not $all) { Exit-Run "The module's packages can't be listed." }
        $apart = [ordered]@{}
        foreach ($line in $exceptions) {
            $name, $tests = $line -split '\s+', 2
            $package = @(Get-GoPackage -Pattern $name)
            if ($package.Count -ne 1 -or $package[0] -notin $all) {
                Exit-Run "race-except: '$name' isn't one package of the module."
            }
            $apart[$package[0]] = $tests
        }
        $passed = $true
        $rest = @($all | Where-Object { -not $apart.Contains($_) })
        if ($rest) {
            $passed = Invoke-GoTest -Package $rest -Race
        }
        Write-Host "Without the race detector: $($apart.Keys -join ', ')"
        $passed = (Invoke-GoTest -Package @($apart.Keys)) -and $passed
        foreach ($package in $apart.Keys | Where-Object { $apart[$_] }) {
            Write-Host "Under the race detector, in $($package): $($apart[$package])"
            # Kept as well as printed: go test passes with a note when no test matches.
            $printed = [System.Collections.Generic.List[string]]::new()
            Invoke-Utf8Output { go test -race -shuffle=on -run $apart[$package] $package } | ForEach-Object {
                Write-Host $_
                $printed.Add($_)
            }
            if ($LASTEXITCODE -ne 0) {
                $passed = $false
            } elseif ($printed -match '\[no tests to run\]') {
                Exit-Run "race-except: no test of $package matches '$($apart[$package])'."
            }
        }
    }
    if (-not $passed) {
        Exit-Run 'The tests failed.'
    }
    & (Join-Path $PSScriptRoot 'Test-CoverageFloor.ps1') -ProfilePath $profilePath -Floor $Floor -Exclude $patterns
    exit $LASTEXITCODE
} finally {
    Pop-Location
    Remove-Item -LiteralPath $profilePath, "$profilePath.part" -Force -ErrorAction SilentlyContinue
}
