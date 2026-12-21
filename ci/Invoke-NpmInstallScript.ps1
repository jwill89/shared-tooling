#Requires -Version 7.4
<#
.SYNOPSIS
Runs the install scripts `npm ci --ignore-scripts` left out, in the order `npm ci` runs them.

.DESCRIPTION
An install from a registry that needs a token fetches the packages with `npm ci
--ignore-scripts` while the token is in ~/.npmrc, so no package's code runs while the token
can be read. Once the token is gone, this runs what a plain `npm ci` would have run, in its
order:
  1. every dependency's preinstall, install and postinstall: `npm rebuild` of each package
     the lockfile marks as having install scripts, which also builds a node-gyp package
     that has none of its own;
  2. then the project's own preinstall, install, postinstall, prepublish, preprepare,
     prepare and postprepare, each that package.json has, one at a time.
A plain `npm rebuild` would run the project's own install scripts before its
dependencies', so the dependencies are named.

A dependency's install script runs only where package.json's allowScripts approves it:
the rebuild is strict, so one neither approved nor denied fails the step, and a denied
one is passed over. Before anything runs, it checks that the front end's .npmrc sets
the same for the developer's machine, strict-allow-scripts=true and a min-release-age
of some days, and stops where it doesn't.

Run it from the folder holding package.json and package-lock.json.

.EXAMPLE
& "$env:CI_TOOLS/Invoke-CiCheck.ps1" -Name 'npm install scripts' -Command 'pwsh -NoProfile -File "$CI_TOOLS/Invoke-NpmInstallScript.ps1"'
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

# npm reads the .npmrc beside package.json, as it does on the developer's machine.
$setting = @{}
foreach ($name in 'strict-allow-scripts', 'min-release-age') {
    $setting[$name] = "$(npm config get $name)".Trim()
    if ($LASTEXITCODE) {
        throw "npm config get $name failed (exit $LASTEXITCODE)."
    }
}
if ($setting['strict-allow-scripts'] -ne 'true' -or $setting['min-release-age'] -notmatch '^[1-9][0-9]*$') {
    throw "The front end's .npmrc gives strict-allow-scripts=$($setting['strict-allow-scripts']) and min-release-age=$($setting['min-release-age']): set strict-allow-scripts=true and min-release-age=3 there (standards/packages.md)."
}

$lock = Get-Content -LiteralPath 'package-lock.json' -Raw | ConvertFrom-Json -AsHashtable
if (-not $lock.Contains('packages')) {
    throw "package-lock.json has no packages section, which npm 7 and later write; run npm install with a current npm and commit the lockfile."
}
# Each installed package with install scripts, by name: node_modules/a, and a nested
# node_modules/a/node_modules/@scope/b. A file: dependency is a link to an entry of its
# own, which says whether it has them. The project's own entry, "", is left to step 2.
$names = @(foreach ($entry in $lock.packages.GetEnumerator()) {
        if ($entry.Key -notmatch '(?:^|/)node_modules/(?<name>(?:@[^/]+/)?[^/]+)$') {
            continue
        }
        $package = if ($entry.Value.link) { $lock.packages[[string] $entry.Value.resolved] } else { $entry.Value }
        if ($package -and $package.hasInstallScript) {
            $Matches.name
        }
    }) | Sort-Object -Unique

if ($names) {
    Write-Host "Running the install scripts package.json's allowScripts approves, of the $(@($names).Count) dependencies that have them: $($names -join ', ')"
    # An array, so npm gets each name as one argument.
    $arguments = @('rebuild', '--strict-allow-scripts') + @($names)
    npm @arguments
    if ($LASTEXITCODE) {
        throw "npm rebuild failed (exit $LASTEXITCODE): a dependency's install script failed, or isn't in package.json's allowScripts (npm install-scripts approve or deny)."
    }
}

$scripts = (Get-Content -LiteralPath 'package.json' -Raw | ConvertFrom-Json -AsHashtable).scripts
foreach ($lifecycle in 'preinstall', 'install', 'postinstall', 'prepublish', 'preprepare', 'prepare', 'postprepare') {
    if ($scripts -and $scripts[$lifecycle]) {
        # --ignore-scripts keeps npm run to the one script, without its pre and post ones,
        # which come in their own turn here.
        npm run --ignore-scripts $lifecycle
        if ($LASTEXITCODE) {
            throw "The project's $lifecycle script failed (exit $LASTEXITCODE)."
        }
    }
}
