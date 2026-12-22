#!/usr/bin/env pwsh
#Requires -Version 7.4

<#
.SYNOPSIS
    Follows what a request brings through a PHP project's code, with Psalm, and fails where it
    reaches something dangerous unchecked.

.DESCRIPTION
    Psalm's taint analysis starts from everything a visitor sends (the query, the form, the
    headers, a PSR-7 or Laravel request) and follows it through every call to where it would
    do harm: SQL, a shell command, a file's path, a page's HTML, a header, a redirect, an
    address the server fetches. Each finding is printed with the way the value took.

    What whoever runs the server sets is trusted (psalm/ServerSettings.php): the environment
    and a command's own arguments. The rest of $_SERVER isn't, since a request's headers are
    in it.

    A finding that can't happen is passed over in the code, with the reason beside it:
    @psalm-taint-escape on the function that makes a value safe (escape the kinds it makes
    safe: sql, file, ssrf, html, header), or @psalm-suppress TaintedSql (the finding's own
    name) on the statement.

    Psalm and its packages are pinned by psalm/composer.lock and installed beside it, not in
    the project, on the first run and when the lock changes. The project's own packages must
    be installed. Only the taint findings count, PHPStan being what checks the types, and
    what keeps Psalm from following a value: a file it can't parse, or a class or function
    it can't find, since it follows nothing past one.

    `task shared:php:taint` runs this, as php.yml does with its taint input.

.PARAMETER Path
    The folder holding the project's composer.json.

.PARAMETER Source
    The folders and files of the project's own code, relative to -Path: each value may hold
    several, separated by spaces. What serves requests, and what that calls.

.PARAMETER Autoload
    The autoloader that finds the classes the code uses, relative to -Path: the framework's
    own, for a project whose framework isn't one of its packages.

.PARAMETER Stub
    A stub file, relative to -Path, that marks the methods a framework hands the request
    through, where Psalm doesn't know the framework: @psalm-taint-source input on each.

.EXAMPLE
    task shared:php:taint DIR=backend SOURCE="app routes public/index.php"

.EXAMPLE
    pwsh shared/lint/php/Invoke-TaintAnalysis.ps1 -Path backend -Source 'app routes public/index.php'
#>
[CmdletBinding()]
param(
    [string] $Path = '.',

    [Parameter(Mandatory)]
    [string[]] $Source,

    [string] $Autoload = 'vendor/autoload.php',

    [string] $Stub
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

Import-Module (Join-Path $PSScriptRoot '../../repo/Utf8Output.psm1') -Force

$project = (Resolve-Path -LiteralPath $Path).ProviderPath
if (-not (Test-Path -LiteralPath (Join-Path $project $Autoload))) {
    throw "$project has no ${Autoload}: install the project's packages first (composer install)."
}
if ($Stub -and -not (Test-Path -LiteralPath (Join-Path $project $Stub))) {
    throw "$Stub isn't in $project."
}
$names = @($Source | ForEach-Object { $_ -split '\s+' } | Where-Object { $_ })
$entries = foreach ($name in $names) {
    $item = Join-Path $project $name
    if (-not (Test-Path -LiteralPath $item)) {
        throw "$name isn't in $project."
    }
    $kind = if (Test-Path -LiteralPath $item -PathType Container) { 'directory' } else { 'file' }
    '    <{0} name="{1}" />' -f $kind, [Security.SecurityElement]::Escape($name)
}

# Psalm, as its lock file has it: installed again when the lock is newer than what is here.
$tool = Join-Path $PSScriptRoot 'psalm'
$lockHash = (Get-FileHash -LiteralPath (Join-Path $tool 'composer.lock') -Algorithm SHA256).Hash
$stamp = Join-Path $tool 'vendor/installed-lock.txt'
if (-not (Test-Path -LiteralPath $stamp) -or (Get-Content -LiteralPath $stamp -Raw).Trim() -ne $lockHash) {
    # --no-plugins and --no-scripts: nothing these packages bring runs during the install.
    composer install --working-dir=$tool --no-interaction --no-progress --no-plugins --no-scripts --quiet
    if ($LASTEXITCODE -ne 0) {
        throw "composer couldn't install Psalm in $tool (exit $LASTEXITCODE)."
    }
    Set-Content -LiteralPath $stamp -Value $lockHash
}

$work = Join-Path ([IO.Path]::GetTempPath()) "taint-$([guid]::NewGuid().ToString('N'))"
$null = New-Item -ItemType Directory -Path $work
try {
    $escape = { param($Text) [Security.SecurityElement]::Escape(($Text -replace '\\', '/')) }
    $config = Join-Path $work 'psalm.xml'
    $stubs = if ($Stub) { "`n  <stubs><file name=`"$(& $escape $Stub)`" /></stubs>" }
    Set-Content -LiteralPath $config -Value @"
<?xml version="1.0"?>
<psalm xmlns="https://getpsalm.org/schema/config" errorLevel="8" resolveFromConfigFile="false"
  autoloader="$(& $escape $Autoload)" cacheDirectory="$(& $escape $work)/cache" findUnusedCode="false">
  <projectFiles>
$($entries -join "`n")
  </projectFiles>
  <plugins>
    <plugin filename="$(& $escape $tool)/ServerSettings.php" />
  </plugins>$stubs
</psalm>
"@
    $psalm = Join-Path $tool 'vendor/vimeo/psalm/psalm'
    $errors = Join-Path $work 'errors.txt'
    Push-Location -LiteralPath $project
    try {
        $output = @(Invoke-Utf8Output -ArgumentList $psalm, $config, $project, $errors -ScriptBlock {
                param($Psalm, $Config, $Project, $Errors)
                php -d memory_limit=3G $Psalm "--config=$Config" "--root=$Project" --taint-analysis --threads=1 --no-progress --no-cache --output-format=json 2> $Errors
            }) -join "`n"
        $code = $LASTEXITCODE
    } finally {
        Pop-Location
    }
    $said = if (Test-Path -LiteralPath $errors) { (Get-Content -LiteralPath $errors -Raw) } else { '' }
    # Exit 2 is issues found. A plugin that couldn't start leaves its framework's requests unread.
    $start = $output.IndexOf('[')
    if ($code -notin 0, 2 -or $start -lt 0 -or "$output$said" -match 'plugin has been disabled') {
        Write-Output $said $output
        throw "Psalm couldn't analyze $project (exit $code)."
    }
    $issues = @($output.Substring($start) | ConvertFrom-Json -Depth 100)
} finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

# The labeled steps of a finding's trace, in order.
function Get-TraceStep {
    param([object] $Node)
    foreach ($entry in @($Node)) {
        if ($null -eq $entry) {
            continue
        }
        if ($entry.PSObject.Properties['label']) {
            $file = if ($entry.file_name) { " $($entry.file_name -replace '\\', '/'):$($entry.line_from)" }
            "$($entry.label)$file"
        }
        foreach ($property in $entry.PSObject.Properties) {
            if ($property.Value -is [array] -or $property.Value -is [pscustomobject]) {
                Get-TraceStep -Node $property.Value
            }
        }
    }
}

# Where Psalm follows nothing on: a file it couldn't parse, and what it couldn't find.
$blind = 'ParseError', 'InvalidSyntax', 'UndefinedClass', 'UndefinedFunction', 'MissingDependency', 'MissingFile', 'UnresolvableInclude'
$unread = @($issues | Where-Object { $_.type -in $blind })
$tainted = @($issues | Where-Object { $_.type -like 'Tainted*' } | Sort-Object file_name, line_from, type)
foreach ($issue in $unread) {
    Write-Output "$($issue.file_name -replace '\\', '/'):$($issue.line_from): $($issue.message)"
}
$last = ''
foreach ($issue in $tainted) {
    $place = "$($issue.file_name -replace '\\', '/'):$($issue.line_from):$($issue.column_from): $($issue.type)"
    if ($place -eq $last) {
        continue
    }
    $last = $place
    Write-Output "${place}: $($issue.message)"
    # Only the steps in the project's own files, each place once.
    $steps = @(Get-TraceStep -Node $issue.taint_trace | Where-Object { $_ -match ' \S+:\d+$' -and $_ -notmatch '\.phpstub:' })
    $steps | Select-Object -Unique | ForEach-Object { "    $_" }
}
if ($unread) {
    Write-Output '' 'Psalm follows nothing past what it can''t read or find, so the check would miss what is there. Give it the autoloader that finds the class (-Autoload).'
}
if ($tainted) {
    Write-Output '' 'Check or escape the value on its way. One that can''t come from a visitor is passed over in the code, its reason beside it (@psalm-taint-escape, @psalm-suppress).'
}
if ($unread -or $tainted) {
    exit 1
}
Write-Output "Taint analysis: nothing a request brings reaches anything dangerous unchecked in $($names -join ', ')."
exit 0
