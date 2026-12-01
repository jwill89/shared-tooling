#!/usr/bin/env pwsh
#Requires -Version 7.4

<#
.SYNOPSIS
    Makes a shared-tooling release: one version everywhere, a CHANGELOG entry, a commit
    and a tag.

.DESCRIPTION
    The whole repo carries one version. This sets it in VERSION (which projects' CI reads
    to check their workflow refs), in lint/web's and test/a11y's package.json (so a
    project's `npm install` always takes the new copy) and in the deploy module's
    manifest. It turns CHANGELOG.md's Unreleased section into the release's, writes the
    compare link of each heading (repo/Update-ChangelogLinks.ps1), commits those files and
    tags the commit v<version>. It doesn't push: it prints the command.

    It refuses when the working tree isn't clean, the branch isn't main, the tag exists,
    the version isn't higher than the last one, or Unreleased lists nothing. Any git call
    that fails stops it. When anything fails before the commit is made, a hook refusing the
    commit among them, it puts the files it wrote back as they were and tags nothing; when
    only the tag fails, it says how to tag the commit or undo it.

.PARAMETER Version
    The new version, such as 1.1.0 (a leading v is fine).

.EXAMPLE
    task release -- 1.1.0
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $Version
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$root = Split-Path -Parent $PSScriptRoot
# The files a release writes, which it commits, or puts back as they were when it fails.
$released = @(
    'VERSION', 'CHANGELOG.md', 'lint/web/package.json', 'lint/web/package-lock.json',
    'test/a11y/package.json', 'test/a11y/package-lock.json', 'deploy/pwsh/SharedDeploy.psd1'
)

# Runs git, and throws with git's message when it fails; returns its output.
function Invoke-Git {
    param([Parameter(Mandatory)] [string[]] $Argument, [Parameter(Mandatory)] [string] $Failure)
    $out = @(git @Argument 2>&1)
    if ($LASTEXITCODE -ne 0) {
        throw "$Failure (git $($Argument -join ' '), exit $LASTEXITCODE): $(($out | ForEach-Object { "$_".Trim() }) -join ' ')"
    }
    $out | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" }
}

Push-Location -LiteralPath $root
try {
    $Version = $Version.TrimStart('v')
    if ($Version -notmatch '^\d+\.\d+\.\d+$') {
        throw "'$Version' isn't a version like 1.1.0."
    }
    $tag = "v$Version"

    $current = (Get-Content -Raw -LiteralPath VERSION).Trim()
    if ([version] $Version -le [version] $current) {
        throw "$Version isn't higher than the current $current."
    }
    if (Invoke-Git -Argument 'status', '--porcelain' -Failure "Couldn't read the working tree's state") {
        throw 'The working tree has changes; commit or stash them first.'
    }
    if ((Invoke-Git -Argument 'branch', '--show-current' -Failure "Couldn't read the branch") -ne 'main') {
        throw 'Releases are made from main.'
    }
    if (Invoke-Git -Argument 'tag', '--list', $tag -Failure "Couldn't list the tags") {
        throw "$tag already exists."
    }
    $before = Invoke-Git -Argument 'rev-parse', 'HEAD' -Failure "Couldn't read HEAD"

    # From here files change: any failure puts them back, the tree having been clean.
    try {
        # The Unreleased section becomes the release's, and a new empty one goes above it.
        $changelog = (Get-Content -Raw -LiteralPath CHANGELOG.md) -replace "`r`n", "`n"
        $match = [regex]::Match($changelog, '(?ms)^## \[Unreleased\]\n(.*?)(?=^## \[|\z)')
        if (-not $match.Success) {
            throw 'CHANGELOG.md has no "## [Unreleased]" section.'
        }
        if ($match.Groups[1].Value -notmatch '(?m)^- ') {
            throw 'CHANGELOG.md lists nothing under Unreleased; say what the release changes first.'
        }
        $date = Get-Date -Format 'yyyy-MM-dd'
        $changelog = $changelog.Remove($match.Index, '## [Unreleased]'.Length).Insert($match.Index, "## [Unreleased]`n`n## [$Version] - $date")
        [IO.File]::WriteAllText((Join-Path $root 'CHANGELOG.md'), $changelog)
        # The new heading and Unreleased get their compare links, from the origin remote.
        & (Join-Path $root 'repo/Update-ChangelogLinks.ps1') -Path 'CHANGELOG.md'
        if ($LASTEXITCODE) {
            throw "Couldn't write CHANGELOG.md's compare links."
        }

        [IO.File]::WriteAllText((Join-Path $root 'VERSION'), "$Version`n")

        # npm writes both package.json and its lockfile, as it formats them.
        foreach ($package in 'lint/web', 'test/a11y') {
            npm version $Version --no-git-tag-version --allow-same-version --prefix $package | Out-Null
            if ($LASTEXITCODE) {
                throw "npm couldn't set the version in $package."
            }
        }

        $manifest = Join-Path $root 'deploy/pwsh/SharedDeploy.psd1'
        $text = Get-Content -Raw -LiteralPath $manifest
        $updated = [regex]::Replace($text, "(ModuleVersion\s*=\s*')[^']*(')", "`${1}$Version`${2}")
        if ($updated -eq $text -and $text -notmatch "ModuleVersion\s*=\s*'$([regex]::Escape($Version))'") {
            throw "No ModuleVersion line in $manifest."
        }
        [IO.File]::WriteAllText($manifest, $updated)

        Invoke-Git -Argument (@('add', '--') + $released) -Failure "Couldn't stage the release's files" | Out-Null
        # A hook can refuse the commit, or git can make none, so HEAD must have moved.
        Invoke-Git -Argument 'commit', '--quiet', '-m', "Release $tag" -Failure "Couldn't commit the release" | Out-Host
        $after = Invoke-Git -Argument 'rev-parse', 'HEAD' -Failure "Couldn't read HEAD after the commit"
        if ($after -eq $before) {
            throw "git made no commit for $tag."
        }
    } catch {
        # Nothing was committed: the index and the files go back to the commit it started on.
        $restore = @(git restore --staged --worktree --source=$before -- @released 2>&1)
        if ($LASTEXITCODE -ne 0) {
            Write-Warning "Couldn't put the release's files back ($($restore -join ' ')); run git restore --staged --worktree -- $($released -join ' ')."
        } else {
            Write-Host "Put the release's files back as they were; nothing was committed or tagged." -ForegroundColor Yellow
        }
        throw
    }

    $out = @(git tag --annotate $tag -m "shared-tooling $tag" 2>&1)
    if ($LASTEXITCODE -ne 0) {
        throw "Committed Release $tag as $($after.Substring(0, 7)), but couldn't tag it ($($out -join ' ')). Tag it with: git tag --annotate $tag -m `"shared-tooling $tag`" $($after.Substring(0, 7)); or undo the commit with: git reset --hard $($before.Substring(0, 7))"
    }

    Write-Host "Released $tag. Push it with:" -ForegroundColor Green
    Write-Host "  git push origin main $tag"
} finally {
    Pop-Location
}
