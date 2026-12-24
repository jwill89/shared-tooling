#!/usr/bin/env pwsh
#Requires -Version 7.6

<#
.SYNOPSIS
    Runs each fuzz test of a Go module for a time, one after another, and fails if any finds a
    crash.

.DESCRIPTION
    go test runs a fuzz test's seeds and saved finds with the rest of the tests, but makes no
    input of its own unless told to, one fuzz test at a time. This finds every FuzzXxx of the
    module and gives each the time asked for:

        go test -run=^$ -fuzz=^FuzzXxx$ -fuzztime=30s ./internal/parse

    An input that crashes one is saved in the package's testdata/fuzz, where go test runs it
    from then on: fix the code and commit the file. The run goes on to the rest and lists
    every one that failed at the end. In CI the saved input is only in the log, which prints
    it.

    A fuzz test uses the CPUs GOMAXPROCS gives, as a job's share on the self-hosted runners,
    or half the machine's, so a desk stays usable.

    `task shared:go:fuzz` runs this, as fuzz.yml does.

.PARAMETER Path
    The Go module's folder; the current folder unless given.

.PARAMETER Seconds
    How long each fuzz test runs.

.PARAMETER Run
    A regular expression the fuzz tests' names match; all of them unless given.

.PARAMETER Package
    The packages to look in, as go list takes them.

.EXAMPLE
    task shared:go:fuzz DIR=backend SECONDS=60

.EXAMPLE
    pwsh shared/test/go/Invoke-GoFuzz.ps1 -Path backend -Seconds 60 -Run FuzzImage ./internal/media
#>
[CmdletBinding()]
param(
    [string] $Path = '.',

    [ValidateRange(1, 86400)]
    [int] $Seconds = 30,

    [string] $Run = '.',

    [Parameter(Position = 0)]
    [string[]] $Package = @('./...')
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

Import-Module (Join-Path $PSScriptRoot '../../repo/Utf8Output.psm1') -Force

Push-Location -LiteralPath $Path
try {
    # The folder and test files of each package, its own and those of its _test package.
    $format = '{{.ImportPath}}|{{.Dir}}|{{join .TestGoFiles ","}},{{join .XTestGoFiles ","}}'
    $packages = @(Invoke-Utf8Output -ArgumentList (, $Package) -ScriptBlock { param($Names) go list -f $format @Names })
    if ($LASTEXITCODE -ne 0) {
        throw "go couldn't list the packages of $Path."
    }
    $targets = [System.Collections.Generic.List[object]]::new()
    foreach ($line in $packages) {
        $name, $folder, $files = $line -split '\|'
        foreach ($file in $files -split ',' | Where-Object { $_ }) {
            foreach ($found in Select-String -LiteralPath (Join-Path $folder $file) -Pattern '^func (Fuzz\w*)\(\w+ \*testing\.F\)') {
                $test = $found.Matches[0].Groups[1].Value
                if ($test -match $Run) {
                    $targets.Add([pscustomobject]@{ Package = $name; Name = $test })
                }
            }
        }
    }
    if (-not $targets.Count) {
        throw "$Path has no fuzz test$(if ($Run -ne '.') { " whose name matches $Run" })."
    }

    $cpus = if ($env:GOMAXPROCS) { [int] $env:GOMAXPROCS } else { [Math]::Max(1, [int] [Math]::Floor([Environment]::ProcessorCount / 2)) }
    $failed = [System.Collections.Generic.List[string]]::new()
    foreach ($target in $targets) {
        Write-Output "$($target.Name) in $($target.Package), for ${Seconds}s"
        # -run=^$ leaves the package's other tests out: go test runs those. Go would spend up to
        # a minute shrinking each input that reaches something new, which for a slow test is all
        # the time it has; 50 tries at it are enough.
        Invoke-Utf8Output { go test '-run=^$' "-fuzz=^$($target.Name)`$" "-fuzztime=${Seconds}s" '-fuzzminimizetime=50x' "-parallel=$cpus" $target.Package } |
            ForEach-Object { "  $_" }
        if ($LASTEXITCODE -ne 0) {
            $failed.Add("$($target.Name) in $($target.Package)")
        }
    }
    if ($failed.Count) {
        Write-Output ''
        Write-Output 'These failed:'
        $failed | ForEach-Object { "  $_" }
        exit 1
    }
    Write-Output "Fuzz tests: $($targets.Count), none found a crash."
    exit 0
} finally {
    Pop-Location
}
