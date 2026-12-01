#Requires -Version 7.4
# scripts/New-Release.ps1 on a scratch repo of the files a release writes, made up and at
# 1.0.0, tagged v1.0.0, with a made-up origin, a line under Unreleased, and this repo's
# copies of New-Release.ps1 and Update-ChangelogLinks.ps1 committed in it. Then it releases
# 1.1.0 there twice, each in this process from the scratch repo's copy, which releases the
# repo it sits in:
#
#   - with a pre-commit hook that refuses every commit: the release fails, tags nothing,
#     leaves HEAD where it was, and puts back every file it wrote, so the tree is clean;
#   - with no hook: the release commits, tags v1.1.0 on that commit, and leaves the tree
#     clean, every file carrying 1.1.0.
#
# The release runs `npm version`, so npm must be on PATH. Git in the scratch repo reads
# none of this machine's settings.

BeforeAll {
    $source = Join-Path $PSScriptRoot '../..'
    $scratch = Join-Path ([IO.Path]::GetTempPath()) ('new-release-test-{0}' -f [guid]::NewGuid())
    $repo = Join-Path $scratch 'shared-tooling'
    $hooks = Join-Path $scratch 'hooks'

    # Runs a native command, and stops the suite when it fails; returns its output.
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
        $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $path)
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

    # Releases 1.1.0 in the scratch repo, in this process; returns every line it wrote and
    # the error it stopped with, if any.
    function Invoke-Release {
        $lines = [System.Collections.Generic.List[string]]::new()
        $thrown = $null
        try {
            & (Join-Path $repo 'scripts/New-Release.ps1') -Version 1.1.0 *>&1 | ForEach-Object { $lines.Add("$_") }
        } catch {
            $thrown = "$_"
            $lines.Add($thrown)
        }
        [pscustomobject]@{ Output = ($lines -join "`n") -replace '\x1b\[[0-9;]*m', ''; Thrown = $thrown }
    }

    $names = 'GIT_CONFIG_GLOBAL', 'GIT_CONFIG_NOSYSTEM', 'GIT_AUTHOR_NAME', 'GIT_AUTHOR_EMAIL', 'GIT_COMMITTER_NAME', 'GIT_COMMITTER_EMAIL'
    $saved = @{}
    foreach ($name in $names) {
        $saved[$name] = [Environment]::GetEnvironmentVariable($name)
    }

    $null = New-Item -ItemType Directory -Path $repo, $hooks
    $env:GIT_CONFIG_GLOBAL = Join-Path $scratch 'gitconfig'
    $null = New-Item -ItemType File -Path $env:GIT_CONFIG_GLOBAL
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
}

AfterAll {
    foreach ($name in $names) {
        [Environment]::SetEnvironmentVariable($name, $saved[$name])
    }
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'New-Release.ps1 with a hook that refuses the commit' {
    BeforeAll {
        Invoke-Checked { git -C $repo config core.hooksPath $hooks }
        try {
            $refused = Invoke-Release
        } finally {
            Invoke-Checked { git -C $repo config --unset core.hooksPath }
        }
        $refusedHead = Invoke-Checked { git -C $repo rev-parse HEAD }
        $refusedTag = Invoke-Checked { git -C $repo tag --list v1.1.0 }
        $refusedStatus = Invoke-Checked { git -C $repo status --porcelain }
    }

    It 'a refused commit fails the release' {
        $refused.Thrown | Should -Not -BeNullOrEmpty -Because "the release should stop with an error, but it printed:`n$($refused.Output)"
        $refused.Output | Should -BeLikeExactly '*The hook refuses this commit.*'
    }

    It 'a refused commit tags nothing' {
        $refusedTag | Should -BeNullOrEmpty
    }

    It 'a refused commit leaves HEAD where it was' {
        $refusedHead | Should -Be $start
    }

    It 'a refused commit puts back every file the release wrote' {
        $refusedStatus | Should -BeNullOrEmpty
        $refused.Output | Should -BeLikeExactly "*Put the release's files back*"
    }
}

Describe 'New-Release.ps1 with nothing in its way' {
    BeforeAll {
        $made = Invoke-Release
        $madeHead = Invoke-Checked { git -C $repo rev-parse HEAD }
        $madeTag = Invoke-Checked { git -C $repo rev-parse --verify --quiet 'refs/tags/v1.1.0^{commit}' }
        $madeStatus = Invoke-Checked { git -C $repo status --porcelain }
    }

    It 'a release with nothing in its way finishes, saying it released v1.1.0' {
        $made.Thrown | Should -BeNullOrEmpty -Because "it printed:`n$($made.Output)"
        $made.Output | Should -BeLikeExactly '*Released v1.1.0.*'
    }

    It 'it commits and tags that commit' {
        $madeHead | Should -Not -Be $start
        $madeTag | Should -Be $madeHead
    }

    It 'it leaves the tree clean' {
        $madeStatus | Should -BeNullOrEmpty
    }

    It 'every file carries 1.1.0' {
        (Get-Content -Raw -LiteralPath (Join-Path $repo 'VERSION')).Trim() | Should -Be '1.1.0' -Because 'VERSION'
        (Get-Content -Raw -LiteralPath (Join-Path $repo 'lint/web/package.json') | ConvertFrom-Json).version | Should -Be '1.1.0' -Because 'lint/web/package.json'
        (Get-Content -Raw -LiteralPath (Join-Path $repo 'test/a11y/package-lock.json') | ConvertFrom-Json -AsHashtable).version | Should -Be '1.1.0' -Because 'test/a11y/package-lock.json'
        (Import-PowerShellDataFile -LiteralPath (Join-Path $repo 'deploy/pwsh/SharedDeploy.psd1')).ModuleVersion | Should -Be '1.1.0' -Because 'the module manifest'
    }

    It 'the CHANGELOG has the release''s heading and compare link' {
        $changelog = Get-Content -Raw -LiteralPath (Join-Path $repo 'CHANGELOG.md')
        $changelog | Should -BeLikeExactly '*## `[1.1.0`] - *'
        $changelog | Should -BeLikeExactly '*`[1.1.0`]: https://github.com/owner/app/compare/v1.0.0...v1.1.0*'
    }
}
