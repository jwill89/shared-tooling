#!/usr/bin/env pwsh
#Requires -Version 7.4

<#
.SYNOPSIS
    Writes the runs-on line of each job that may run on a self-hosted runner, so a scheduled
    run, another repo's pull request and Dependabot's branches go to GitHub's runners instead.

.DESCRIPTION
    A job reaches the self-hosted runners through the repo's CI_RUNNER variable. It shares
    that machine and its caches with every other job, and a Windows one runs there as the
    machine's user, so code nobody on the repo has read must not run in it: a pull request
    from another repo (one since deleted included), and a Dependabot branch, which brings in
    packages as they are published. A scheduled run goes to GitHub's runners too: the
    self-hosted ones run only while started, and one would wait for them until GitHub
    canceled it, a day later.

    Every runs-on in .github/workflows that reads vars.CI_RUNNER must be one of three
    lines, whatever release of GitHub's image each names: a Linux job's, a Windows job's,
    and that of a job that needs the distro's Docker:

      runs-on: ${{ (<others>) && 'ubuntu-24.04' || vars.CI_RUNNER || 'ubuntu-24.04' }}
      runs-on: ${{ !(<others>) && vars.CI_RUNNER && format('{0}-windows', vars.CI_RUNNER) || 'windows-2025' }}
      runs-on: ${{ !(<others>) && vars.CI_RUNNER && format('{0}-docker', vars.CI_RUNNER) || 'ubuntu-24.04' }}

    where <others> is the condition in $others below. A line in an older form, one that
    leaves out no scheduled run, forks alone or nobody, is rewritten in place, keeping the
    image it names, and so is the comment above it that an older form had. A line in any other form is reported
    and left as it is. With -Check nothing is written, and each line that isn't one of the
    three is reported.

    A job that gets its runner some other way, such as from matrix.os, is passed over: what
    it runs on isn't known here.

    The shared docs.yml workflow runs this with -Check, as `task shared:docs:check` does,
    and `task shared:update` runs it without.

.PARAMETER Path
    The project. Defaults to the current folder.

.PARAMETER Check
    Report the lines to change instead of writing them.

.EXAMPLE
    pwsh shared/repo/Sync-RunsOn.ps1

.EXAMPLE
    pwsh shared/repo/Sync-RunsOn.ps1 -Check
#>
[CmdletBinding()]
param(
    [string] $Path = '.',
    [switch] $Check
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

# True for a scheduled run, for a pull request from another repo, and for a Dependabot
# branch's pushes and pull requests.
$others = "github.event_name == 'schedule' || github.event.pull_request && github.event.pull_request.head.repo.full_name != github.repository || startsWith(github.head_ref || github.ref_name, 'dependabot/')"
# The same, before scheduled runs were in it.
$unscheduled = "github.event.pull_request && github.event.pull_request.head.repo.full_name != github.repository || startsWith(github.head_ref || github.ref_name, 'dependabot/')"

# Each kind of runner's line, and the older forms it replaces. IMAGE is GitHub's image.
$forms = @(
    @{
        Line  = "($others) && 'IMAGE' || vars.CI_RUNNER || 'IMAGE'"
        Older = "($unscheduled) && 'IMAGE' || vars.CI_RUNNER || 'IMAGE'", "github.event.pull_request.head.repo.fork && 'IMAGE' || vars.CI_RUNNER || 'IMAGE'", "vars.CI_RUNNER || 'IMAGE'"
    }
    @{
        Line  = "!($others) && vars.CI_RUNNER && format('{0}-windows', vars.CI_RUNNER) || 'IMAGE'"
        Older = "!($unscheduled) && vars.CI_RUNNER && format('{0}-windows', vars.CI_RUNNER) || 'IMAGE'", "!github.event.pull_request.head.repo.fork && vars.CI_RUNNER && format('{0}-windows', vars.CI_RUNNER) || 'IMAGE'", "vars.CI_RUNNER && format('{0}-windows', vars.CI_RUNNER) || 'IMAGE'"
    }
    @{
        Line  = "!($others) && vars.CI_RUNNER && format('{0}-docker', vars.CI_RUNNER) || 'IMAGE'"
        Older = @("!($unscheduled) && vars.CI_RUNNER && format('{0}-docker', vars.CI_RUNNER) || 'IMAGE'")
    }
)

# The comments an older line had above it, and what replaces them, indented as they were.
$olderComments = @(
    , @('# A pull request from a fork runs on GitHub''s runners, never on a self-hosted one.')
    , @('# Another repo''s pull request, and Dependabot''s branches, run on GitHub''s runners, never', '# on a self-hosted one.')
)
$comment = '# A scheduled run, another repo''s pull request, and Dependabot''s branches run on', '# GitHub''s runners, never on a self-hosted one.'

# Whether a runs-on value, its spaces taken out, is the expression given, naming any image;
# the image is in $Matches.image.
function Get-ValuePattern {
    param([string] $Expression)
    '^\$\{\{' + [regex]::Escape($Expression -replace '\s').Replace('IMAGE', '(?<image>(?:ubuntu|windows|macos)-[\w.-]+)') + '\}\}$'
}

# The line a runs-on value should be: the value itself when it is right, its replacement
# when it is an older form, and nothing when it is neither.
function Get-RunsOn {
    param([string] $Value)
    $bare = $Value -replace '\s'
    foreach ($form in $forms) {
        if ($bare -match (Get-ValuePattern $form.Line)) {
            return $Value
        }
        foreach ($older in $form.Older) {
            if ($bare -match (Get-ValuePattern $older)) {
                return '${{ ' + $form.Line.Replace('IMAGE', $Matches.image) + ' }}'
            }
        }
    }
}

$project = (Resolve-Path -LiteralPath $Path).ProviderPath
$folder = Join-Path $project '.github/workflows'
$files = @(if (Test-Path -LiteralPath $folder) {
        Get-ChildItem -LiteralPath $folder -File -Include '*.yml', '*.yaml' -Recurse | Sort-Object FullName
    })

$right = 0
$written = 0
$problems = 0
foreach ($file in $files) {
    $name = [IO.Path]::GetRelativePath($project, $file.FullName) -replace '\\', '/'
    $text = [IO.File]::ReadAllText($file.FullName)
    $newline = $text.Contains("`r`n") ? "`r`n" : "`n"
    $lines = [System.Collections.Generic.List[string]]::new([string[]] ($text -split '\r?\n'))
    $changed = $false
    # The line's number in the file as it was, which a comment grown by a line moves.
    $added = 0
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -notmatch '^(?<indent> *)runs-on:(?<value>.*)$') {
            continue
        }
        $indent = $Matches.indent
        # The value as YAML reads it: the lines indented under the key are part of it, and
        # its quotes, a block's marker and a comment after it aren't.
        $value = $Matches.value
        $last = $i
        while ($last + 1 -lt $lines.Count -and $lines[$last + 1] -match '^(?<indent> *)\S' -and $Matches.indent.Length -gt $indent.Length) {
            $last++
            $value += ' ' + $lines[$last].Trim()
        }
        if ($value -notmatch '\bvars\.CI_RUNNER\b') {
            continue
        }
        $value = ($value -replace '(?<=\}\}["'']?)\s+#.*$' -replace '^\s*[>|][-+]?(?=\s)').Trim().Trim('"')
        $want = Get-RunsOn $value
        if ($want -eq $value) {
            $right++
            continue
        }
        $number = $i + 1 - $added
        if ($Check -or -not $want) {
            $problems++
            Write-Output "${name}:${number}:$($indent.Length + 1): this job can run a scheduled run, another repo's pull request or a Dependabot branch on a self-hosted runner."
            continue
        }
        $lines.RemoveRange($i, $last - $i + 1)
        $lines.Insert($i, "${indent}runs-on: $want")
        foreach ($older in $olderComments) {
            $count = $older.Count
            if ($i -lt $count -or (@($lines.GetRange($i - $count, $count)) -join "`n") -cne (@($older | ForEach-Object { "$indent$_" }) -join "`n")) {
                continue
            }
            $lines.RemoveRange($i - $count, $count)
            $lines.InsertRange($i - $count, [string[]] @($comment | ForEach-Object { "$indent$_" }))
            $i += $comment.Count - $count
            $added += $comment.Count - $count
            break
        }
        $written++
        $changed = $true
        Write-Output "${name}: line $number now sends scheduled runs, other repos' pull requests and Dependabot's branches to GitHub's runners."
    }
    if ($changed) {
        [IO.File]::WriteAllText($file.FullName, $lines -join $newline)
    }
}

if ($problems) {
    Write-Output $(if ($Check) {
            'Run `task shared:runs-on:sync`, which rewrites the older forms, and write any it leaves as shared-tooling''s README (Self-hosted runners) or runner/README.md (Windows jobs, Docker for a job) gives it.'
        } else {
            'Write each as shared-tooling''s README (Self-hosted runners) or runner/README.md (Windows jobs, Docker for a job) gives it.'
        })
    exit 1
}
if (-not $written) {
    Write-Output $(if ($right) { "Jobs that may run on a self-hosted runner: $right, each sending scheduled runs, other repos' code and Dependabot's branches to GitHub's runners." } else { 'No job reads CI_RUNNER.' })
}
exit 0
