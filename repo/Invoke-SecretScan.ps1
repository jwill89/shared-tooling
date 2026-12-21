#!/usr/bin/env pwsh
#Requires -Version 7.4

<#
.SYNOPSIS
    Looks for secrets with gitleaks: in every commit of the repo's history, or in what the
    next commit adds.

.DESCRIPTION
    gitleaks reads each commit's changes for anything shaped like a key, a token or a
    password, by its default rules. It prints where each one is and its fingerprint, never
    its value (--redact), so a secret it finds doesn't land in a log as well.

    A finding that is no secret, such as a made-up token a test uses, is passed over by its
    fingerprint (commit:file:rule:line) in the .gitleaksignore at the repo's root, one a
    line under a # comment saying why. A value still in the tree can instead carry a
    gitleaks:allow comment on its own line.

    With -Staged it reads only what `git commit` would record now, as the pre-commit hook
    `task shared:repo:sync` installs runs it. Without, it reads every commit, as the shared
    docs.yml workflow runs it, which checks out the whole history for it.

    gitleaks is built from source at the version given (ci/go-tool.sh, or go run on
    Windows), so it needs Go, except on the self-hosted runners, whose image holds the build.

.PARAMETER Path
    The repo. Defaults to the current folder.

.PARAMETER Version
    The gitleaks release.

.PARAMETER Staged
    Read only the staged changes.

.EXAMPLE
    pwsh shared/repo/Invoke-SecretScan.ps1 -Version 8.30.1

.EXAMPLE
    pwsh shared/repo/Invoke-SecretScan.ps1 -Version 8.30.1 -Staged
#>
[CmdletBinding()]
param(
    [string] $Path = '.',
    [Parameter(Mandatory)]
    [ValidatePattern('^\d+\.\d+\.\d+$')]
    [string] $Version,
    [switch] $Staged
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

$tool = "github.com/zricethezav/gitleaks/v8@v$Version"
# gitleaks looks for .gitleaksignore in the folder it runs from unless told where.
$arguments = @('git', '--no-banner', '--verbose', '--redact=100', '--gitleaks-ignore-path', $Path)
$arguments += $Staged ? @('--pre-commit', '--staged', '--log-level', 'warn') : @('--log-level', 'info')
$arguments += $Path

if ($IsWindows) {
    if (-not (Get-Command go -ErrorAction SilentlyContinue)) {
        throw 'Go is not on PATH: gitleaks is built with go run. Install Go (https://go.dev/dl/) and try again.'
    }
    go run $tool @arguments
} else {
    bash (Join-Path -Path $PSScriptRoot -ChildPath '../ci/go-tool.sh') $tool @arguments
}
$code = $LASTEXITCODE
if ($code -ne 0) {
    $what = $Staged ? 'the staged changes' : "$Path's history"
    throw "gitleaks found a secret in $what, or couldn't run (exit $code); what it found is above, without the value. A real secret comes out and is changed where it is used; a value that is no secret goes in .gitleaksignore by its fingerprint, with a comment saying why."
}
