#Requires -Version 7.6
<#
.SYNOPSIS
Fetches the Dalamud files a plugin compiles against, held to one release by its checksum.

.DESCRIPTION
XIVLauncher installs those files on a player's machine; a CI job has no launcher, so it
takes the archive Dalamud publishes them in. `latest.zip` there changes with every Dalamud
release, so what a build compiles against, and runs analyzers from, would be whatever is
there that day. This takes the archive as one commit of that repo holds it, and unpacks it
only if its SHA-256 is the one recorded here.

A release of these files moves both, so a new Dalamud reaches a project's CI when the
project takes that release (AGENTS.md, A release, has the commands).

In a GitHub Actions job, the steps after this one see DALAMUD_HOME.

.PARAMETER Destination
The folder to unpack into, made afresh.

.PARAMETER Url
Another archive to take, such as a testing build's. It needs -Sha256.

.PARAMETER Sha256
The SHA-256 that archive must have.

.EXAMPLE
pwsh shared/ci/Get-Dalamud.ps1 -Destination "$RUNNER_TEMP/dalamud"
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$Destination,

    [string]$Url = '',

    [ValidatePattern('^([0-9a-fA-F]{64})?$')]
    [string]$Sha256 = ''
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

if ([bool]$Url -ne [bool]$Sha256) {
    throw 'Another Dalamud archive needs both its -Url and its -Sha256.'
}
if (-not $Url) {
    # Dalamud 15.0.4.3, 2026-12-12.
    $Url = 'https://raw.githubusercontent.com/goatcorp/dalamud-distrib/def51a4c46309bc091803ca4b83df5154387699c/latest.zip'
    $Sha256 = 'e91ca4fc52599221dd754f54c9c965b17ca8329479047b7da75f44082cdcea96'
}

$archive = Join-Path ([IO.Path]::GetTempPath()) "dalamud-$([guid]::NewGuid()).zip"
try {
    curl --fail --silent --show-error --location --retry 3 --output $archive $Url
    if ($LASTEXITCODE -ne 0) {
        throw "Couldn't fetch the Dalamud archive from $Url (curl exit code $LASTEXITCODE)."
    }
    $actual = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash
    if ($actual -ne $Sha256) {
        throw "The Dalamud archive at $Url isn't the one expected: its SHA-256 is $($actual.ToLowerInvariant()), not $($Sha256.ToLowerInvariant()). Nothing was unpacked."
    }
    if (Test-Path -LiteralPath $Destination) {
        Remove-Item -LiteralPath $Destination -Recurse -Force
    }
    $folder = (New-Item -ItemType Directory -Force -Path $Destination).FullName
    [IO.Compression.ZipFile]::ExtractToDirectory($archive, $folder)
} finally {
    Remove-Item -LiteralPath $archive -Force -ErrorAction SilentlyContinue
}

if ($env:GITHUB_ENV) {
    Add-Content -LiteralPath $env:GITHUB_ENV -Value "DALAMUD_HOME=$folder"
}
Write-Host "Dalamud is in $folder."
