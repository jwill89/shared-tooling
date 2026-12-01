#!/usr/bin/env pwsh
#Requires -Version 7.4

<#
.SYNOPSIS
    Tests scripts/New-Release.ps1 on a scratch repo: what `task test:scripts` runs.

.DESCRIPTION
    Makes a scratch repo of the files a release writes, made up and at 1.0.0, tagged
    v1.0.0, with a made-up origin and a line under Unreleased, and this repo's copies of
    New-Release.ps1 and Update-ChangelogLinks.ps1 committed in it. Then it releases 1.1.0
    there twice, each in a pwsh of its own:

      - with a pre-commit hook that refuses every commit: the release fails, tags nothing,
        leaves HEAD where it was, and puts back every file it wrote, so the tree is clean;
      - with no hook: the release commits, tags v1.1.0 on that commit, and leaves the tree
        clean, every file carrying 1.1.0.

    Git in the scratch repo reads none of this machine's settings. Prints ok or FAIL for
    each check, with the release's output when one fails, and exits 1 when any fails.

.EXAMPLE
    pwsh scripts/Test-NewRelease.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

$source = Split-Path -Parent $PSScriptRoot
$pwsh = (Get-Process -Id $PID).Path
$scratch = Join-Path ([IO.Path]::GetTempPath()) ('new-release-test-{0}' -f [guid]::NewGuid())
$repo = Join-Path $scratch 'shared-tooling'
$hooks = Join-Path $scratch 'hooks'

# Runs a native command, and stops the test when it fails.
function Invoke-Checked {
    param([scriptblock] $Command)
    $out = & $Command
    if ($LASTEXITCODE) {
        throw "{$Command} failed (exit $LASTEXITCODE)."
    }
    $out
}

# Writes a file of the scratch repo, LF only, making its folder.
function Write-RepoFile {
    param([string] $Name, [string] $Text)
    $path = Join-Path $repo $Name
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $path) | Out-Null
    [IO.File]::WriteAllText($path, $Text)
}

# A package.json and its lockfile at 1.0.0, as npm writes them.
function Write-Package {
    param([string] $Folder, [string] $Name)
    $manifest = [ordered]@{ name = $Name; version = '1.0.0'; private = $true }
    $lock = [ordered]@{
        name            = $Name
        version         = '1.0.0'
        lockfileVersion = 3
        requires        = $true
        packages        = [ordered]@{ '' = [ordered]@{ name = $Name; version = '1.0.0' } }
    }
    Write-RepoFile "$Folder/package.json" (($manifest | ConvertTo-Json -Depth 5) + "`n")
    Write-RepoFile "$Folder/package-lock.json" (($lock | ConvertTo-Json -Depth 5) + "`n")
}

# Releases 1.1.0 in the scratch repo; returns its exit code and output.
function Invoke-Release {
    $out = & $pwsh -NoProfile -File (Join-Path $repo 'scripts/New-Release.ps1') -Version 1.1.0 2>&1 | ForEach-Object { "$_" }
    [pscustomobject]@{ Code = $LASTEXITCODE; Output = ($out -join "`n") -replace '\x1b\[[0-9;]*m', '' }
}

$names = 'GIT_CONFIG_GLOBAL', 'GIT_CONFIG_NOSYSTEM', 'GIT_AUTHOR_NAME', 'GIT_AUTHOR_EMAIL', 'GIT_COMMITTER_NAME', 'GIT_COMMITTER_EMAIL'
$saved = @{}
foreach ($name in $names) {
    $saved[$name] = [Environment]::GetEnvironmentVariable($name)
}
$failed = 0
$runs = @()
try {
    New-Item -ItemType Directory -Path $repo, $hooks | Out-Null
    $env:GIT_CONFIG_GLOBAL = Join-Path $scratch 'gitconfig'
    New-Item -ItemType File -Path $env:GIT_CONFIG_GLOBAL | Out-Null
    $env:GIT_CONFIG_NOSYSTEM = '1'
    $env:GIT_AUTHOR_NAME = $env:GIT_COMMITTER_NAME = 'Test'
    $env:GIT_AUTHOR_EMAIL = $env:GIT_COMMITTER_EMAIL = 'test@example.com'

    # The repo at 1.0.0, with a change waiting under Unreleased.
    Write-RepoFile 'VERSION' "1.0.0`n"
    Write-RepoFile 'CHANGELOG.md' ("# Changelog`n`n## [Unreleased]`n`n### Fixed`n`n- Something a project would notice.`n`n## [1.0.0] - 2026-01-01`n`n### Added`n`n- The first release.`n`n" +
        "[Unreleased]: https://github.com/owner/app/compare/v1.0.0...HEAD`n[1.0.0]: https://github.com/owner/app/releases/tag/v1.0.0`n")
    Write-Package 'lint/web' '@example/lint-web'
    Write-Package 'test/a11y' '@example/test-a11y'
    Write-RepoFile 'deploy/pwsh/SharedDeploy.psd1' "@{`n    ModuleVersion = '1.0.0'`n}`n"
    foreach ($file in 'scripts/New-Release.ps1', 'repo/Update-ChangelogLinks.ps1') {
        Write-RepoFile $file ((Get-Content -Raw -LiteralPath (Join-Path $source $file)) -replace "`r`n", "`n")
    }
    Invoke-Checked { git -C $repo init --quiet -b main }
    Invoke-Checked { git -C $repo remote add origin https://github.com/owner/app.git }
    Invoke-Checked { git -C $repo add -A }
    Invoke-Checked { git -C $repo commit --quiet -m 'Release v1.0.0' }
    Invoke-Checked { git -C $repo tag --annotate v1.0.0 -m 'shared-tooling v1.0.0' }
    $start = Invoke-Checked { git -C $repo rev-parse HEAD }

    # A hook that refuses every commit.
    $hook = Join-Path $hooks 'pre-commit'
    [IO.File]::WriteAllText($hook, "#!/bin/sh`necho 'The hook refuses this commit.' >&2`nexit 1`n")
    if (-not $IsWindows) {
        Invoke-Checked { chmod +x $hook }
    }
    Invoke-Checked { git -C $repo config core.hooksPath $hooks }
    $refused = Invoke-Release
    $refusedHead = Invoke-Checked { git -C $repo rev-parse HEAD }
    $refusedTag = Invoke-Checked { git -C $repo tag --list v1.1.0 }
    $refusedStatus = Invoke-Checked { git -C $repo status --porcelain }
    $runs += $refused

    # The same release with nothing in its way.
    Invoke-Checked { git -C $repo config --unset core.hooksPath }
    $made = Invoke-Release
    $madeHead = Invoke-Checked { git -C $repo rev-parse HEAD }
    $madeTag = Invoke-Checked { git -C $repo rev-parse --verify --quiet 'refs/tags/v1.1.0^{commit}' }
    $madeStatus = Invoke-Checked { git -C $repo status --porcelain }
    $runs += $made
    $versions = @(
        (Get-Content -Raw -LiteralPath (Join-Path $repo 'VERSION')).Trim()
        (Get-Content -Raw -LiteralPath (Join-Path $repo 'lint/web/package.json') | ConvertFrom-Json).version
        (Get-Content -Raw -LiteralPath (Join-Path $repo 'test/a11y/package-lock.json') | ConvertFrom-Json -AsHashtable).version
        (Import-PowerShellDataFile -LiteralPath (Join-Path $repo 'deploy/pwsh/SharedDeploy.psd1')).ModuleVersion
    )
    $changelog = Get-Content -Raw -LiteralPath (Join-Path $repo 'CHANGELOG.md')

    $checks = [ordered]@{
        'a refused commit fails the release'                        = $refused.Code -ne 0 -and $refused.Output.Contains('The hook refuses this commit.')
        'a refused commit tags nothing'                             = -not $refusedTag
        'a refused commit leaves HEAD where it was'                 = $refusedHead -eq $start
        'a refused commit puts back every file the release wrote'   = -not $refusedStatus -and $refused.Output.Contains("Put the release's files back")
        'a release with nothing in its way exits 0'                 = $made.Code -eq 0 -and $made.Output.Contains('Released v1.1.0.')
        'it commits and tags that commit'                           = $madeHead -ne $start -and $madeTag -eq $madeHead
        'it leaves the tree clean'                                  = -not $madeStatus
        'every file carries 1.1.0'                                  = @($versions | Where-Object { $_ -ne '1.1.0' }).Count -eq 0
        'the CHANGELOG has the release''s heading and compare link' = $changelog.Contains('## [1.1.0] - ') -and $changelog.Contains('[1.1.0]: https://github.com/owner/app/compare/v1.0.0...v1.1.0')
    }
    foreach ($check in $checks.GetEnumerator()) {
        if ($check.Value) {
            Write-Host "ok    $($check.Key)"
        } else {
            $failed++
            Write-Host "FAIL  $($check.Key)"
        }
    }
    if ($failed) {
        foreach ($run in $runs) {
            Write-Host "A release (exit $($run.Code)) printed:"
            $run.Output -split "`n" | ForEach-Object { Write-Host "  $_" }
        }
    }
} finally {
    foreach ($name in $names) {
        [Environment]::SetEnvironmentVariable($name, $saved[$name])
    }
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}
exit $(if ($failed) { 1 } else { 0 })
