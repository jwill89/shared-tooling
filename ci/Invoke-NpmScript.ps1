#Requires -Version 7.4
<#
.SYNOPSIS
Runs a front end's npm scripts as a job's checks, in order, those joined by + at once.

.DESCRIPTION
Takes the list web.yml's scripts input holds: npm scripts separated by spaces or newlines,
each run in the current folder through Invoke-CiCheck.ps1, which records it for the run's
report. Scripts joined by + (`lint+typecheck+format:check`) run at the same time, each in a
process of its own, and each one's whole output is printed as it ends, so the log never
mixes two.

The next script starts once every script of the one before has ended, and only if they all
passed. So when one of a joined set fails, the others still finish and report what they
found, and nothing after the set runs. The script exits with the first failed script's exit
code, in the order listed.

Join only scripts that don't write what another of them reads: a check that generates a file
and compares it runs on its own, before the linters that read the file.

.PARAMETER Script
The npm scripts, as the scripts input lists them.

.PARAMETER Shell
The bash each script's check runs in.

.EXAMPLE
& "$env:CI_TOOLS/Invoke-NpmScript.ps1" -Script 'lint+typecheck+format:check test build'
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [AllowEmptyString()]
    [string]$Script,

    [string]$Shell = 'bash'
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
Import-Module (Join-Path $PSScriptRoot '../repo/Utf8Output.psm1') -Force

$check = Join-Path $PSScriptRoot 'Invoke-CiCheck.ps1'
# The name is bash's to expand, from each check's own environment.
$command = 'npm run "$SCRIPT"'

function Invoke-ScriptSet {
    # Runs the scripts at once and prints each one's output as it ends; returns the first
    # failed one's exit code, in the order given, or 0.
    param([string[]]$Name)
    Write-Host "Running at once, each one's output printed as it ends: $($Name -join ', ')"
    $utf8 = [Text.UTF8Encoding]::new($false)
    $runs = @(foreach ($item in $Name) {
            $start = [Diagnostics.ProcessStartInfo]::new([Environment]::ProcessPath)
            foreach ($argument in '-NoProfile', '-NonInteractive', '-File', $check, '-Name', "npm run $item", '-Command', $command, '-Shell', $Shell, '-Group') {
                $start.ArgumentList.Add($argument)
            }
            $start.WorkingDirectory = (Get-Location -PSProvider FileSystem).ProviderPath
            $start.UseShellExecute = $false
            $start.RedirectStandardOutput = $true
            $start.RedirectStandardError = $true
            $start.StandardOutputEncoding = $utf8
            $start.StandardErrorEncoding = $utf8
            $start.Environment['SCRIPT'] = $item
            # A failed check appends to the job's summary, which two at once can't: each
            # gets a file of its own, added to the summary below.
            $summary = $null
            if ($env:GITHUB_STEP_SUMMARY) {
                $summary = Join-Path ([IO.Path]::GetTempPath()) "summary-$([guid]::NewGuid()).md"
                $start.Environment['GITHUB_STEP_SUMMARY'] = $summary
            }
            $process = [Diagnostics.Process]::Start($start)
            [pscustomobject]@{
                Process = $process
                Output  = $process.StandardOutput.ReadToEndAsync()
                Problem = $process.StandardError.ReadToEndAsync()
                Summary = $summary
                Code    = $null
            }
        })
    $left = [Collections.Generic.List[object]]::new($runs)
    while ($left.Count) {
        $run = $left[[Threading.Tasks.Task]::WaitAny([Threading.Tasks.Task[]]@($left.Output))]
        $run.Process.WaitForExit()
        $run.Code = $run.Process.ExitCode
        Write-Host ($run.Output.Result + $run.Problem.Result).TrimEnd()
        if ($run.Summary -and (Test-Path -LiteralPath $run.Summary)) {
            Get-Content -LiteralPath $run.Summary -Raw | Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -NoNewline -Encoding utf8NoBOM
            Remove-Item -LiteralPath $run.Summary
        }
        $run.Process.Dispose()
        $null = $left.Remove($run)
    }
    $failed = @($runs | Where-Object Code)
    if ($failed) { $failed[0].Code } else { 0 }
}

# A + with spaces or a line's end beside it joins as one without.
foreach ($set in -split ($Script -replace '\s*\+\s*', '+') | Where-Object { $_ }) {
    $names = @($set -split '\+')
    if ($names -contains '') {
        throw "The scripts list has a + with no script on one side of it: '$set'."
    }
    if ($names.Count -eq 1) {
        $env:SCRIPT = $names[0]
        & $check -Name "npm run $($names[0])" -Command $command -Shell $Shell -Group
        $code = $LASTEXITCODE
    } else {
        # The checks share this console, which each reads its command's output through.
        $code = Invoke-Utf8Output -ArgumentList (, $names) -ScriptBlock { param($Set) Invoke-ScriptSet -Name $Set }
    }
    if ($code) {
        exit $code
    }
}
exit 0
