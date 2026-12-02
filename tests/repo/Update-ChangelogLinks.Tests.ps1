#Requires -Version 7.4
# repo/Update-ChangelogLinks.ps1, run in this process on scratch repos whose path holds a space
# and a letter outside ASCII, with a made-up origin and the tags each case needs, git reading
# none of this machine's settings. Each case writes a CHANGELOG.md, runs the script, and
# checks the file after, the warnings, and the exit code.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../Scratch.psm1') -Force
    $links = Join-Path $PSScriptRoot '../../repo/Update-ChangelogLinks.ps1'
    $scratch = Get-ScratchFolder -Name 'changelog-links-test'
    $git = Enter-ScratchGit -Folder $scratch
    $url = 'https://github.com/owner/app'

    # A changelog with an Unreleased heading (unless -NoUnreleased) and the versions given,
    # newest first, then the link references given.
    function Get-Changelog {
        param([string[]] $Version = @(), [string[]] $Reference = @(), [switch] $NoUnreleased)
        $lines = @('# Changelog', '', 'All notable changes.', '')
        if (-not $NoUnreleased) {
            $lines += '## [Unreleased]', '', '### Added', '', '- Something.', ''
        }
        foreach ($item in $Version) {
            $lines += "## [$item] - 2026-11-01", '', "- In $item.", ''
        }
        ($lines + $Reference) -join "`n"
    }

    # A repo with the origin given and the tags given, each on a commit of its own, holding
    # the changelog text at the path given.
    function Initialize-Repo {
        param([string] $Text, [string[]] $Tag = @(), [string] $Origin = 'git@github.com:owner/app.git', [string] $File = 'CHANGELOG.md')
        $repo = Initialize-ScratchRepo -Path (Join-Path $scratch ([guid]::NewGuid().ToString('N').Substring(0, 8))) -Origin $Origin
        Add-ScratchFile -Repo $repo -File @{ $File = $Text }
        Invoke-Checked { git -C $repo add -A }
        Invoke-Checked { git -C $repo commit --quiet -m 'Changelog' }
        foreach ($item in $Tag) {
            Invoke-Checked { git -C $repo commit --quiet --allow-empty -m "Release $item" }
            Invoke-Checked { git -C $repo tag $item }
        }
        $repo
    }

    # Runs the script in this process from the folder given; returns its exit code, every line
    # it wrote, and the error it stopped with.
    function Invoke-ChangelogLink {
        param([string] $In, [hashtable] $Parameters = @{})
        $lines = [System.Collections.Generic.List[string]]::new()
        $thrown = $null
        Set-Variable -Name LASTEXITCODE -Value 0 -Scope Global
        Push-Location -LiteralPath $In
        try {
            & $links @Parameters *>&1 | ForEach-Object { $lines.Add("$_") }
        } catch {
            $thrown = "$_"
        } finally {
            Pop-Location
        }
        [pscustomobject]@{ Code = $LASTEXITCODE; Lines = $lines.ToArray(); Output = $lines -join "`n"; Thrown = $thrown }
    }

    # The link references at the foot of a file.
    function Get-Foot {
        param([string] $Path)
        @([IO.File]::ReadAllText($Path) -split "`n" | Where-Object { $_ -match '^\[(Unreleased|\d[^\]]*)\]: ' })
    }
}

AfterAll {
    Exit-ScratchGit -Saved $git
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Update-ChangelogLinks.ps1' {
    It 'writes a link for Unreleased and each version, newest first, in one block at the foot' {
        $text = Get-Changelog -Version '1.2.0', '1.1.0', '1.0.0' -Reference '[Unreleased]: https://old.example.com/x', '[docs]: https://example.com/docs', '[1.0.0]: https://old.example.com/y'
        $repo = Initialize-Repo -Text $text -Tag 'v1.0.0', 'v1.1.0', 'v1.2.0'
        $run = Invoke-ChangelogLink -In $repo
        $run.Thrown | Should -BeNullOrEmpty -Because $run.Output
        $run.Code | Should -Be 0
        $run.Lines | Should -Be 'CHANGELOG.md: 4 compare links written.'
        [IO.File]::ReadAllText((Join-Path $repo 'CHANGELOG.md')) | Should -BeExactly ((Get-Changelog -Version '1.2.0', '1.1.0', '1.0.0' -Reference '[docs]: https://example.com/docs') + "`n`n" + (@(
                    "[Unreleased]: $url/compare/v1.2.0...HEAD"
                    "[1.2.0]: $url/compare/v1.1.0...v1.2.0"
                    "[1.1.0]: $url/compare/v1.0.0...v1.1.0"
                    "[1.0.0]: $url/releases/tag/v1.0.0"
                ) -join "`n") + "`n")
    }

    It 'changes nothing when the links are already current' {
        $repo = Initialize-Repo -Text (Get-Changelog -Version '1.0.0') -Tag 'v1.0.0'
        $null = Invoke-ChangelogLink -In $repo
        $before = [IO.File]::ReadAllText((Join-Path $repo 'CHANGELOG.md'))
        $run = Invoke-ChangelogLink -In $repo
        $run.Lines | Should -Be 'CHANGELOG.md: compare links already current.'
        [IO.File]::ReadAllText((Join-Path $repo 'CHANGELOG.md')) | Should -BeExactly $before
    }

    It 'writes the file with LF endings' {
        $repo = Initialize-Repo -Text ((Get-Changelog -Version '1.0.0') -replace "`n", "`r`n")
        $null = Invoke-ChangelogLink -In $repo
        [IO.File]::ReadAllText((Join-Path $repo 'CHANGELOG.md')) | Should -Not -BeLikeExactly "*`r*"
    }

    It 'links Unreleased to the commits when no version is out yet' {
        $repo = Initialize-Repo -Text (Get-Changelog)
        $null = Invoke-ChangelogLink -In $repo
        Get-Foot -Path (Join-Path $repo 'CHANGELOG.md') | Should -Be "[Unreleased]: $url/commits/HEAD"
    }

    It 'writes no Unreleased link without its heading' {
        $repo = Initialize-Repo -Text (Get-Changelog -Version '1.0.0' -NoUnreleased) -Tag 'v1.0.0'
        $null = Invoke-ChangelogLink -In $repo
        Get-Foot -Path (Join-Path $repo 'CHANGELOG.md') | Should -Be "[1.0.0]: $url/releases/tag/v1.0.0"
    }

    It 'links every version as its tag will answer in a repo with no tags yet, warning of nothing' {
        $repo = Initialize-Repo -Text (Get-Changelog -Version '1.1.0', '1.0.0')
        $run = Invoke-ChangelogLink -In $repo
        Get-Foot -Path (Join-Path $repo 'CHANGELOG.md') | Should -Be @("[Unreleased]: $url/compare/v1.1.0...HEAD", "[1.1.0]: $url/compare/v1.0.0...v1.1.0", "[1.0.0]: $url/releases/tag/v1.0.0")
        $run.Lines | Should -HaveCount 1
    }

    It 'links the oldest tagged version to its own tag page, naming each older one never tagged' {
        $repo = Initialize-Repo -Text (Get-Changelog -Version '1.2.0', '1.1.0', '1.0.0', '0.9.0') -Tag 'v1.1.0', 'v1.2.0'
        $run = Invoke-ChangelogLink -In $repo
        Get-Foot -Path (Join-Path $repo 'CHANGELOG.md') | Should -Be @(
            "[Unreleased]: $url/compare/v1.2.0...HEAD"
            "[1.2.0]: $url/compare/v1.1.0...v1.2.0"
            "[1.1.0]: $url/releases/tag/v1.1.0"
            "[1.0.0]: $url/releases/tag/v1.0.0"
            "[0.9.0]: $url/releases/tag/v0.9.0"
        )
        $run.Lines | Should -Contain "CHANGELOG.md: 0.9.0 was never tagged (there is no v0.9.0), so its heading links to a tag page that doesn't exist, and 1.1.0 links to its own tag page. Tag 0.9.0's release commit as v0.9.0, or drop the 0.9.0 heading (standards/docs-and-agents.md)."
        $run.Lines | Should -Contain "CHANGELOG.md: 1.0.0 was never tagged (there is no v1.0.0), so its heading links to a tag page that doesn't exist, and 1.1.0 links to its own tag page. Tag 1.0.0's release commit as v1.0.0, or drop the 1.0.0 heading (standards/docs-and-agents.md)."
        $run.Output | Should -Not -BeLikeExactly '*check -TagPrefix*'
    }

    It 'names a version below the newest with no tag, which usually means the wrong prefix' {
        $repo = Initialize-Repo -Text (Get-Changelog -Version '1.2.0', '1.1.0', '1.0.0') -Tag 'v1.0.0', 'v1.2.0'
        $run = Invoke-ChangelogLink -In $repo
        $run.Lines | Should -Contain 'CHANGELOG.md: no tag for v1.1.0; check -TagPrefix.'
    }

    It 'reads four-number and pre-release versions' {
        $repo = Initialize-Repo -Text (Get-Changelog -Version '4.0.0.1', '1.0.0-beta.2') -Tag 'v1.0.0-beta.2', 'v4.0.0.1'
        $null = Invoke-ChangelogLink -In $repo
        Get-Foot -Path (Join-Path $repo 'CHANGELOG.md') | Should -Be @("[Unreleased]: $url/compare/v4.0.0.1...HEAD", "[4.0.0.1]: $url/compare/v1.0.0-beta.2...v4.0.0.1", "[1.0.0-beta.2]: $url/releases/tag/v1.0.0-beta.2")
    }

    It 'links a part''s changelog with its own tag prefix' {
        $repo = Initialize-Repo -Text (Get-Changelog -Version '1.1.0', '1.0.0') -Tag 'plugin-v1.0.0', 'plugin-v1.1.0', 'v9.0.0' -File 'plugin/CHANGELOG.md'
        $run = Invoke-ChangelogLink -In $repo -Parameters @{ Path = 'plugin/CHANGELOG.md'; TagPrefix = 'plugin-v' }
        $run.Lines | Should -Be 'plugin/CHANGELOG.md: 3 compare links written.'
        Get-Foot -Path (Join-Path $repo 'plugin/CHANGELOG.md') | Should -Be @("[Unreleased]: $url/compare/plugin-v1.1.0...HEAD", "[1.1.0]: $url/compare/plugin-v1.0.0...plugin-v1.1.0", "[1.0.0]: $url/releases/tag/plugin-v1.0.0")
    }

    It 'refuses a tag prefix with characters a tag can''t hold' {
        $repo = Initialize-Repo -Text (Get-Changelog)
        (Invoke-ChangelogLink -In $repo -Parameters @{ TagPrefix = 'v*' }).Thrown | Should -BeLikeExactly '*TagPrefix*'
    }

    It 'reads the repo''s address from an origin of the form <Origin>' -ForEach @(
        @{ Origin = 'git@github.com:owner/app.git' }
        @{ Origin = 'https://github.com/owner/app.git' }
        @{ Origin = 'https://github.com/owner/app' }
        @{ Origin = 'https://user@github.com/owner/app/' }
        @{ Origin = 'ssh://git@github.com/owner/app.git' }
    ) {
        $repo = Initialize-Repo -Text (Get-Changelog) -Origin $Origin
        $null = Invoke-ChangelogLink -In $repo
        Get-Foot -Path (Join-Path $repo 'CHANGELOG.md') | Should -Be "[Unreleased]: $url/commits/HEAD"
    }

    It 'stops on an origin it can''t read an address from' {
        $repo = Initialize-Repo -Text (Get-Changelog) -Origin 'not a url'
        (Invoke-ChangelogLink -In $repo).Thrown | Should -BeExactly "Can't read a repo address from the remote 'not a url'; pass -RepoUrl."
    }

    It 'stops on a changelog in a repo with no origin' {
        $repo = Initialize-ScratchRepo -Path (Join-Path $scratch "no origin $([guid]::NewGuid().ToString('N'))") -Origin '' -File @{ 'CHANGELOG.md' = (Get-Changelog) }
        (Invoke-ChangelogLink -In $repo).Thrown | Should -BeExactly 'CHANGELOG.md is in no repo with an origin remote; pass -RepoUrl.'
    }

    It 'takes -RepoUrl in place of the origin, its trailing slash dropped' {
        $repo = Initialize-Repo -Text (Get-Changelog)
        $null = Invoke-ChangelogLink -In $repo -Parameters @{ RepoUrl = 'https://github.com/owner/other/' }
        Get-Foot -Path (Join-Path $repo 'CHANGELOG.md') | Should -Be '[Unreleased]: https://github.com/owner/other/commits/HEAD'
    }

    It 'takes a path that names a file whole, spaces and all, and splits one that doesn''t' {
        $repo = Initialize-Repo -Text (Get-Changelog) -File "My Notes/CHANGE LOG $([char]0xE9).md"
        Add-ScratchFile -Repo $repo -File @{ 'a.md' = (Get-Changelog); 'b.md' = (Get-Changelog) }
        $whole = Invoke-ChangelogLink -In $repo -Parameters @{ Path = "My Notes/CHANGE LOG $([char]0xE9).md" }
        $whole.Lines | Should -Be "My Notes/CHANGE LOG $([char]0xE9).md: 1 compare links written."
        $listed = Invoke-ChangelogLink -In $repo -Parameters @{ Path = 'a.md, b.md' }
        $listed.Lines | Should -Be @('a.md: 1 compare links written.', 'b.md: 1 compare links written.')
    }

    It 'fails on a changelog that isn''t there, after writing the others' {
        $repo = Initialize-Repo -Text (Get-Changelog)
        $run = Invoke-ChangelogLink -In $repo -Parameters @{ Path = 'missing.md', 'CHANGELOG.md' }
        $run.Code | Should -Be 1
        $run.Lines | Should -Be @('CHANGELOG.md: 1 compare links written.', 'missing.md: no such file.', 'Write the links with task shared:changelog:links (standards/docs-and-agents.md).')
    }

    Context 'with -Check' {
        It 'passes a changelog whose headings and links match, changing nothing' {
            $repo = Initialize-Repo -Text (Get-Changelog -Version '1.0.0') -Tag 'v1.0.0'
            $null = Invoke-ChangelogLink -In $repo
            $before = [IO.File]::ReadAllText((Join-Path $repo 'CHANGELOG.md'))
            $run = Invoke-ChangelogLink -In $repo -Parameters @{ Check = $true }
            $run.Code | Should -Be 0 -Because $run.Output
            $run.Lines | Should -HaveCount 0
            [IO.File]::ReadAllText((Join-Path $repo 'CHANGELOG.md')) | Should -BeExactly $before
        }

        It 'fails on a heading with no link and a link with no heading, changing nothing' {
            $text = Get-Changelog -Version '1.1.0', '1.0.0' -Reference '[Unreleased]: https://example.com/u', '[1.0.0]: https://example.com/a', '[0.9.0]: https://example.com/b'
            $repo = Initialize-Repo -Text $text
            $run = Invoke-ChangelogLink -In $repo -Parameters @{ Check = $true }
            $run.Code | Should -Be 1
            $run.Lines | Should -Be @(
                'CHANGELOG.md: ## [1.1.0] has no link reference at the foot of the file.'
                'CHANGELOG.md: [0.9.0] has a link reference but no heading.'
                'Write the links with task shared:changelog:links (standards/docs-and-agents.md).'
            )
            [IO.File]::ReadAllText((Join-Path $repo 'CHANGELOG.md')) | Should -BeExactly $text
        }
    }
}
