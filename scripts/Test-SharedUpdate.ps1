#!/usr/bin/env pwsh
#Requires -Version 7.4

<#
.SYNOPSIS
    Tests repo/Update-SharedTooling.ps1, and repo/Test-SharedVersion.ps1 after it, in a
    project whose path holds a letter outside ASCII: what `task test:scripts` and CI's
    script-tests job run.

.DESCRIPTION
    Makes a scratch shared-tooling repo of the files the update uses, tagged v1.0.0 and
    v1.0.1 (annotated, as a release is), and a scratch project in a folder whose name has
    a space and an accented letter. The project holds that repo as a submodule at shared/
    on v1.0.0, calls a shared workflow at v1.0.0 beside a commented-out call, and keeps its
    .editorconfig and .gitattributes with the project marker. Then it runs the update to v1.0.1 with -SkipInstall in a pwsh of its
    own, as `task shared:update` does, with the console on code page 437 on Windows, as a
    console that isn't UTF-8 has it.

    Checks that the update exits 0, that the submodule is on v1.0.1, that the workflow ref
    names v1.0.1 and the commented-out one is left, that both repo files are synced with
    the project's own lines kept, and, on Windows, that the console's code page is still
    437 afterwards. Then that Test-SharedVersion.ps1, given the submodule's full path as the
    shared task gives it, passes the project, and fails it once the submodule has a commit
    past the tag while its VERSION still says v1.0.1. Git in the scratch
    repos reads none of this machine's settings. Prints ok or FAIL for each check, with
    the update's output when one fails, and exits 1 when any fails.

.EXAMPLE
    pwsh scripts/Test-SharedUpdate.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

$source = Split-Path -Parent $PSScriptRoot
$pwsh = (Get-Process -Id $PID).Path
$marker = '# ---- project: lines below this one are this repo''s own ----'
$scratch = Join-Path ([IO.Path]::GetTempPath()) ('shared-update-test-{0}' -f [guid]::NewGuid())
$shared = Join-Path $scratch 'shared-tooling'
$project = Join-Path $scratch "Example R$([char]0xE9)sum$([char]0xE9) Site"
$workflow = Join-Path $project '.github/workflows/ci.yml'

# Runs a native command, and stops the test when it fails.
function Invoke-Checked {
    param([scriptblock] $Command)
    & $Command
    if ($LASTEXITCODE) {
        throw "{$Command} failed (exit $LASTEXITCODE)."
    }
}

$names = 'GIT_CONFIG_GLOBAL', 'GIT_CONFIG_NOSYSTEM', 'GIT_AUTHOR_NAME', 'GIT_AUTHOR_EMAIL', 'GIT_COMMITTER_NAME', 'GIT_COMMITTER_EMAIL'
$saved = @{}
foreach ($name in $names) {
    $saved[$name] = [Environment]::GetEnvironmentVariable($name)
}
$console = [Console]::OutputEncoding
$failed = 0
try {
    New-Item -ItemType Directory -Path $shared, (Split-Path -Parent $workflow) | Out-Null
    $env:GIT_CONFIG_GLOBAL = Join-Path $scratch 'gitconfig'
    New-Item -ItemType File -Path $env:GIT_CONFIG_GLOBAL | Out-Null
    $env:GIT_CONFIG_NOSYSTEM = '1'
    $env:GIT_AUTHOR_NAME = $env:GIT_COMMITTER_NAME = 'Test'
    $env:GIT_AUTHOR_EMAIL = $env:GIT_COMMITTER_EMAIL = 'test@example.com'

    # shared-tooling, as much of it as the update uses, at two releases.
    foreach ($file in 'repo/Update-SharedTooling.ps1', 'repo/Sync-RepoFiles.ps1', 'repo/Test-SharedVersion.ps1', 'repo/Utf8Output.psm1', 'repo/Version.psm1', 'repo/editorconfig', 'repo/gitattributes') {
        $to = Join-Path $shared $file
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $to) | Out-Null
        Copy-Item -LiteralPath (Join-Path $source $file) -Destination $to
    }
    Invoke-Checked { git -C $shared init --quiet -b main }
    Invoke-Checked { git -C $shared add -A }
    Invoke-Checked { git -C $shared commit --quiet -m 'Release v1.0.0' }
    Invoke-Checked { git -C $shared tag v1.0.0 }
    Set-Content -LiteralPath (Join-Path $shared 'VERSION') -Value '1.0.1'
    Invoke-Checked { git -C $shared add -A }
    Invoke-Checked { git -C $shared commit --quiet -m 'Release v1.0.1' }
    Invoke-Checked { git -C $shared tag --annotate v1.0.1 -m 'shared-tooling v1.0.1' }

    # The project, on v1.0.0.
    $example = '    # uses: jwill89/shared-tooling/.github/workflows/docs.yml@v0.9.0'
    Set-Content -LiteralPath $workflow -Value 'jobs:', '  docs:', $example, '    uses: jwill89/shared-tooling/.github/workflows/docs.yml@v1.0.0'
    foreach ($name in '.editorconfig', '.gitattributes') {
        Set-Content -LiteralPath (Join-Path $project $name) -Value '# an older copy', '', $marker, '# the project''s own'
    }
    Set-Content -LiteralPath (Join-Path $project 'AGENTS.md') -Value '# AGENTS.md'
    Invoke-Checked { git -C $project init --quiet -b main }
    Invoke-Checked { git -C $project -c protocol.file.allow=always submodule --quiet add $shared shared }
    Invoke-Checked { git -C (Join-Path $project 'shared') checkout --quiet v1.0.0 }
    Invoke-Checked { git -C $project add -A }
    Invoke-Checked { git -C $project commit --quiet -m 'Take shared-tooling v1.0.0' }

    if ($IsWindows) {
        [Console]::OutputEncoding = [Text.Encoding]::GetEncoding(437)
    }
    Push-Location -LiteralPath $project
    try {
        $out = & $pwsh -NoProfile -File (Join-Path $project 'shared/repo/Update-SharedTooling.ps1') -Version v1.0.1 -SkipInstall 2>&1
        $code = $LASTEXITCODE
    } finally {
        Pop-Location
    }
    # A process of its own reads the console's code page afresh.
    $after = if ($IsWindows) { & $pwsh -NoProfile -Command '[Console]::OutputEncoding.CodePage' } else { '437' }

    $release = "$(git -C (Join-Path $project 'shared') describe --tags --exact-match)"

    # The version check, as the shared task runs it: on the tag's commit, then past it.
    $versionCheck = Join-Path $project 'shared/repo/Test-SharedVersion.ps1'
    $onTag = & $pwsh -NoProfile -File $versionCheck -Path $project -Shared (Join-Path $project 'shared') 2>&1
    $onTagCode = $LASTEXITCODE
    Invoke-Checked { git -C (Join-Path $project 'shared') commit --quiet --allow-empty -m 'Past the release' }
    $pastTag = & $pwsh -NoProfile -File $versionCheck -Path $project -Shared (Join-Path $project 'shared') 2>&1
    $pastTagCode = $LASTEXITCODE

    $synced = foreach ($name in 'editorconfig', 'gitattributes') {
        $want = ((Get-Content -Raw -LiteralPath (Join-Path $source "repo/$name")) -replace "`r`n", "`n").TrimEnd("`n") + "`n`n$marker`n# the project's own`n"
        ((Get-Content -Raw -LiteralPath (Join-Path $project ".$name")) -replace "`r`n", "`n") -ceq $want
    }
    $checks = [ordered]@{
        'the update exits 0'                                       = $code -eq 0
        'the submodule is on v1.0.1'                               = $release -eq 'v1.0.1'
        'the workflow ref names v1.0.1'                            = (Get-Content -Raw -LiteralPath $workflow).Contains('docs.yml@v1.0.1')
        'the commented-out call is left as it was'                 = (Get-Content -Raw -LiteralPath $workflow).Contains($example)
        'the repo files are synced, the project''s own lines kept' = $synced -notcontains $false
        'the console''s code page is as it was'                    = "$after" -eq '437'
        'the version check passes the submodule on the tag'        = $onTagCode -eq 0 -and "$onTag".Contains('1 shared workflow refs match shared')
        'the version check fails a submodule past the tag'         = $pastTagCode -eq 1 -and "$pastTag".Contains("not at v1.0.1's")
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
        Write-Host "The update (exit $code) printed:"
        $out | ForEach-Object { Write-Host "  $_" }
        Write-Host "The version check on the tag (exit $onTagCode) printed:"
        $onTag | ForEach-Object { Write-Host "  $_" }
        Write-Host "The version check past the tag (exit $pastTagCode) printed:"
        $pastTag | ForEach-Object { Write-Host "  $_" }
    }
} finally {
    if ($IsWindows) {
        [Console]::OutputEncoding = $console
    }
    foreach ($name in $names) {
        [Environment]::SetEnvironmentVariable($name, $saved[$name])
    }
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}
exit $(if ($failed) { 1 } else { 0 })
