#!/usr/bin/env pwsh
#Requires -Version 7.6

<#
.SYNOPSIS
    Fails when a workflow uploads an artifact without saying how many days GitHub keeps it.

.DESCRIPTION
    Every step in the project's .github folder, its workflows and its own actions alike,
    that uses actions/upload-artifact (or its merge action) must set retention-days.
    Without it an artifact is kept for the repo's default, 90 days unless its settings say
    otherwise, and a private repo's artifacts count against its owner's storage for all of
    them, whichever runner the job ran on.

    A retention-days of 0 asks for that same default, so it fails too. An expression, such as
    ${{ inputs.retention-days }}, passes: its value isn't known here.

    The shared docs.yml workflow runs this, as `task shared:docs:check` does.

.PARAMETER Path
    The project. Defaults to the current folder.

.EXAMPLE
    pwsh shared/repo/Test-ArtifactRetention.ps1
#>
[CmdletBinding()]
param(
    [string] $Path = '.'
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

# A step's line that calls the action, its value quoted or not; a commented-out one doesn't
# match.
$usesPattern = '^(?<indent> *(?:- +)?)uses: *[''"]?actions/upload-artifact(?:/merge)?@'
# The setting on a line of its own, or inside `with: { ... }`.
$retentionPattern = '(?:^|[\s{,])retention-days:[ ]*(?<value>\$\{\{.*?\}\}|''[^'']*''|"[^"]*"|[^\s,}#]+)?'

# The retention-days of the step whose uses: is at the index given, or nothing when the step
# doesn't set it. The step's keys share a column: it starts at the list dash before that
# column, and ends at the next line that starts to the left of it.
function Get-StepRetention {
    param([string[]] $Line, [int] $Index, [int] $Column)
    $first = $Index
    while ($first -gt 0 -and -not ($Line[$first] -match '^ *- +(?=\S)' -and $Matches[0].Length -eq $Column)) {
        $first--
    }
    for ($i = $first; $i -lt $Line.Count; $i++) {
        $text = $Line[$i]
        if ($text -match '^\s*(#|$)') {
            continue
        }
        if ($i -gt $Index -and $text.Length - $text.TrimStart().Length -lt $Column) {
            return
        }
        if ($text -match $retentionPattern) {
            return ([string] $Matches.value).Trim("'", '"', ' ')
        }
    }
}

$project = (Resolve-Path -LiteralPath $Path).ProviderPath
$folder = Join-Path $project '.github'
$files = @(if (Test-Path -LiteralPath $folder) {
        Get-ChildItem -LiteralPath $folder -File -Include '*.yml', '*.yaml' -Recurse | Sort-Object FullName
    })

$uploads = 0
$problems = 0
foreach ($file in $files) {
    $name = [IO.Path]::GetRelativePath($project, $file.FullName) -replace '\\', '/'
    $lines = @(Get-Content -LiteralPath $file.FullName)
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -notmatch $usesPattern) {
            continue
        }
        $uploads++
        $column = $Matches.indent.Length
        $days = Get-StepRetention -Line $lines -Index $i -Column $column
        if ($days -and $days -ne '0') {
            continue
        }
        $problems++
        $why = if ($days -eq '0') { 'sets retention-days: 0, the repo''s default' } else { 'sets no retention-days' }
        Write-Output "${name}:$($i + 1):$($column + 1): this upload $why, so GitHub keeps it 90 days unless the repo's settings say otherwise."
    }
}

if ($problems) {
    Write-Output 'Set retention-days under the step''s with: 1 for a build a later job of the run takes, 7 for what explains a failure.'
    exit 1
}
Write-Output $(if ($uploads) { "Artifact uploads: $uploads, each with its retention-days." } else { 'No artifact uploads.' })
exit 0
