#Requires -Version 7.4
# What a deploy ships and what the host runs: the release found among a checkout's tags, its
# own checkout to build from, the clean-tree and tagged-HEAD checks, on scratch git repos
# whose origin is a local bare repo; and the record of the release on the host, with
# Invoke-SshOnce standing in for the SSH client.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../../deploy/pwsh/SharedDeploy.psd1') -Force
    Import-Module (Join-Path $PSScriptRoot 'LinuxHost.psm1') -Function Get-TestConnection -Force
    Mock -ModuleName SharedDeploy Write-Host { }

    # Every git here, the module's among them, runs with a made-up identity, and with the
    # user's own hooks, signing and line-ending conversion turned off.
    $gitEnvironment = [ordered]@{
        GIT_AUTHOR_NAME     = 'Example'
        GIT_AUTHOR_EMAIL    = 'dev@example.com'
        GIT_COMMITTER_NAME  = 'Example'
        GIT_COMMITTER_EMAIL = 'dev@example.com'
        GIT_CONFIG_COUNT    = '4'
        GIT_CONFIG_KEY_0    = 'commit.gpgsign'
        GIT_CONFIG_VALUE_0  = 'false'
        GIT_CONFIG_KEY_1    = 'tag.gpgsign'
        GIT_CONFIG_VALUE_1  = 'false'
        GIT_CONFIG_KEY_2    = 'core.hooksPath'
        GIT_CONFIG_VALUE_2  = (Join-Path $TestDrive 'no-hooks')
        GIT_CONFIG_KEY_3    = 'core.autocrlf'
        GIT_CONFIG_VALUE_3  = 'false'
    }
    $savedGitEnvironment = @{}
    foreach ($name in $gitEnvironment.Keys) {
        $savedGitEnvironment[$name] = [System.Environment]::GetEnvironmentVariable($name)
        [System.Environment]::SetEnvironmentVariable($name, $gitEnvironment[$name])
    }

    function Invoke-TestGit {
        param([string]$Path, [string[]]$Argument)
        $out = & git -C $Path @Argument 2>&1
        if ($LASTEXITCODE -ne 0) { throw "git $($Argument -join ' ') failed in ${Path}: $out" }
        $out
    }
    function Add-TestCommit {
        param([string]$Path, [string]$Text, [string]$Tag)
        [System.IO.File]::WriteAllText((Join-Path $Path 'VERSION'), "$Text`n")
        $null = Invoke-TestGit -Path $Path -Argument 'add', 'VERSION'
        $null = Invoke-TestGit -Path $Path -Argument 'commit', '--quiet', '-m', $Text
        if ($Tag) { $null = Invoke-TestGit -Path $Path -Argument 'tag', $Tag }
    }

    # A bare origin and a clone of it: releases v1.0.0, v1.2.0 and v1.10.0 on main, an
    # api-v2.0.0 tag, a v9.0.0 on a branch never merged, and a commit on main after the last
    # release.
    $origin = Join-Path $TestDrive 'origin.git'
    $work = Join-Path $TestDrive 'example-work-tree'
    $null = Invoke-TestGit -Path $TestDrive -Argument 'init', '--quiet', '--bare', '-b', 'main', $origin
    $null = Invoke-TestGit -Path $TestDrive -Argument 'clone', '--quiet', $origin, $work
    Add-TestCommit -Path $work -Text '1.0.0' -Tag 'v1.0.0'
    Add-TestCommit -Path $work -Text '1.2.0' -Tag 'v1.2.0'
    $null = Invoke-TestGit -Path $work -Argument 'tag', 'api-v2.0.0'
    Add-TestCommit -Path $work -Text '1.10.0' -Tag 'v1.10.0'
    $null = Invoke-TestGit -Path $work -Argument 'checkout', '--quiet', '-b', 'side'
    Add-TestCommit -Path $work -Text '9.0.0' -Tag 'v9.0.0'
    $null = Invoke-TestGit -Path $work -Argument 'checkout', '--quiet', 'main'
    Add-TestCommit -Path $work -Text 'unreleased'
    $null = Invoke-TestGit -Path $work -Argument 'push', '--quiet', '-u', 'origin', 'main', '--tags'
}

AfterAll {
    # git writes its objects read-only, which the test drive's own cleanup cannot remove.
    Get-ChildItem -LiteralPath $TestDrive -Force | Remove-Item -Recurse -Force
    foreach ($name in $savedGitEnvironment.Keys) {
        [System.Environment]::SetEnvironmentVariable($name, $savedGitEnvironment[$name])
    }
}

Describe 'New-ReleaseTree and Remove-ReleaseTree' {
    BeforeAll {
        function Get-WorktreeCount {
            param([string]$Path)
            @(Invoke-TestGit -Path $Path -Argument 'worktree', 'list', '--porcelain' | Where-Object { $_ -like 'worktree *' }).Count
        }
    }

    It 'checks the release out detached in a folder of its own under the temp folder, and removes it and git''s record of it' {
        $tree = New-ReleaseTree -Path $work -Tag 'v1.2.0'
        try {
            # Named after the checkout, letters and digits alone, cut to 12.
            Split-Path -Path $tree -Leaf | Should -Match '^rel-exampleworkt-[0-9a-f]{6}$'
            Split-Path -Path $tree -Parent | Should -Be ([System.IO.Path]::GetTempPath().TrimEnd([System.IO.Path]::DirectorySeparatorChar))
            [System.IO.File]::ReadAllText((Join-Path $tree 'VERSION')) | Should -Be "1.2.0`n"
            "$(Invoke-TestGit -Path $tree -Argument 'rev-parse', 'HEAD')".Trim() | Should -Be "$(Invoke-TestGit -Path $work -Argument 'rev-parse', 'v1.2.0^{commit}')".Trim()
            & git -C $tree symbolic-ref -q HEAD 2>&1 | Out-Null
            $LASTEXITCODE | Should -Not -Be 0
            Get-WorktreeCount -Path $work | Should -Be 2
        } finally {
            Remove-ReleaseTree -Path $tree -Repository $work
        }
        Test-Path -LiteralPath $tree | Should -BeFalse
        Get-WorktreeCount -Path $work | Should -Be 1
    }

    It 'removes what it made and throws when a folder to install has no lockfile' {
        { New-ReleaseTree -Path $work -Tag 'v1.2.0' -Npm 'web' } | Should -Throw 'web has no package-lock.json in v1.2.0.'
        Get-WorktreeCount -Path $work | Should -Be 1
    }

    It 'throws when the release is not there' {
        { New-ReleaseTree -Path $work -Tag 'v7.7.7' } | Should -Throw 'git worktree add could not check out v7.7.7.'
        Get-WorktreeCount -Path $work | Should -Be 1
    }

    It 'checks nothing out with -WhatIf' {
        New-ReleaseTree -Path $work -Tag 'v1.2.0' -WhatIf | Should -BeNullOrEmpty
        Get-WorktreeCount -Path $work | Should -Be 1
    }

    It 'leaves quietly when the folder is gone already' {
        { Remove-ReleaseTree -Path (Join-Path $TestDrive 'rel-gone') -Repository $work -WarningAction Stop } | Should -Not -Throw
    }
}

Describe 'Get-DeployRelease, Get-ReleaseTag and Assert-CleanWorkingTree on a checkout no branch of which is tracked' {
    BeforeAll {
        $alone = Join-Path $TestDrive 'alone'
        $null = Invoke-TestGit -Path $TestDrive -Argument 'init', '--quiet', '-b', 'main', $alone
        Add-TestCommit -Path $alone -Text '0.1.0' -Tag 'v0.1.0'
        # An origin that cannot be reached.
        $null = Invoke-TestGit -Path $alone -Argument 'remote', 'add', 'origin', (Join-Path $TestDrive 'missing.git')
    }

    It 'looks on HEAD when the checkout tracks no branch, and among the local tags when it cannot fetch' {
        $release = Get-DeployRelease -Path $alone -WarningVariable warned -WarningAction SilentlyContinue
        $release.Tag | Should -Be 'v0.1.0'
        $release.Branch | Should -Be 'HEAD'
        $release.Since | Should -Be 0
        "$warned" | Should -Be 'Could not fetch the tags; looking among the local ones.'
    }

    It 'gives the tag on HEAD' {
        Get-ReleaseTag -Path $alone | Should -Be 'v0.1.0'
    }

    It 'passes a clean working tree' {
        { Assert-CleanWorkingTree -Path $alone } | Should -Not -Throw
    }

    It 'lists what is not committed, a name outside ASCII as it is' {
        $name = "caf$([char]0x00E9).txt"
        $file = Join-Path $alone $name
        [System.IO.File]::WriteAllText($file, 'menu')
        try {
            $thrown = { Assert-CleanWorkingTree -Path $alone } | Should -Throw -PassThru
            $thrown.Exception.Message | Should -BeExactly "Working tree is not clean. Commit or stash first:`n?? $name"
        } finally {
            Remove-Item -LiteralPath $file -Force
        }
    }

    It 'refuses HEAD with no tag on it' {
        Add-TestCommit -Path $alone -Text 'after'
        { Get-ReleaseTag -Path $alone } | Should -Throw 'HEAD is not tagged. Deploys ship tagged commits only.'
    }

    It 'throws when no release is tagged at all' {
        { Get-DeployRelease -Path $alone -Match 'release-*' -WarningAction SilentlyContinue } | Should -Throw 'No release (release-*) is tagged on HEAD yet.*'
    }

    It 'throws when the folder is not a repository' {
        $plain = Join-Path $TestDrive 'plain'
        $null = New-Item -ItemType Directory -Path $plain -Force
        { Assert-CleanWorkingTree -Path $plain } | Should -Throw "git status failed in $plain; is this the repository?"
    }
}

Describe 'Get-DeployRelease' {
    It 'takes the newest release by version on the branch the checkout tracks, with the commits after it' {
        $release = Get-DeployRelease -Path $work
        $release.Tag | Should -Be 'v1.10.0'
        $release.Branch | Should -Be 'origin/main'
        $release.Since | Should -Be 1
        $release.Commit | Should -Be "$(Invoke-TestGit -Path $work -Argument 'rev-parse', 'v1.10.0^{commit}')".Trim()
    }

    It 'takes the tags -Match names' {
        $release = Get-DeployRelease -Path $work -Match 'api-v*'
        $release.Tag | Should -Be 'api-v2.0.0'
        $release.Since | Should -Be 2
    }

    # This one moves origin's main on, so it runs last.
    It 'fetches the tags first, so a release CI has tagged since is the one taken' {
        $ci = Join-Path $TestDrive 'ci'
        $null = Invoke-TestGit -Path $TestDrive -Argument 'clone', '--quiet', $origin, $ci
        Add-TestCommit -Path $ci -Text '1.11.0' -Tag 'v1.11.0'
        $null = Invoke-TestGit -Path $ci -Argument 'push', '--quiet', 'origin', 'main', 'v1.11.0'
        $release = Get-DeployRelease -Path $work
        $release.Tag | Should -Be 'v1.11.0'
        $release.Since | Should -Be 0
    }
}

Describe 'Get-DeployedRelease and Set-DeployedRelease' {
    BeforeAll {
        Mock -ModuleName SharedDeploy Invoke-SshOnce {
            $script:Sent.Add($Script)
            $script:Answer
        }
        function Get-RunResult {
            param([int]$ExitCode = 0, [string[]]$Line = @())
            [pscustomobject]@{ ExitCode = $ExitCode; Lines = [string[]]$Line; ClientError = [string[]]@(); Started = $true }
        }
    }
    BeforeEach {
        $script:Sent = [System.Collections.Generic.List[string]]::new()
        $script:Answer = Get-RunResult
    }

    It 'reads the release the host recorded, from the SSH user''s ~/.shared-deploy' {
        $script:Answer = Get-RunResult -Line 'v1.2.0  ', 'stray'
        Get-DeployedRelease -Name 'example' -Connection (Get-TestConnection) | Should -BeExactly 'v1.2.0'
        $script:Sent[0] | Should -Match "(?m)^name='example'$"
        $script:Sent[0] | Should -Match ([regex]::Escape('cat "$HOME/.shared-deploy/$name" 2>/dev/null || true'))
    }

    It 'reads nothing when the host has no record yet' {
        Get-DeployedRelease -Name 'example' -Connection (Get-TestConnection) | Should -BeExactly ''
    }

    It 'records the release whole, for the SSH user alone' {
        Set-DeployedRelease -Name 'example-backend' -Release 'v1.2.0' -Connection (Get-TestConnection)
        $script = $script:Sent[0]
        $script | Should -Match "(?m)^name='example-backend'$"
        $script | Should -Match "(?m)^release='v1\.2\.0'$"
        $script | Should -Match '(?m)^umask 077$'
        $script | Should -Match ([regex]::Escape('mv -f "$HOME/.shared-deploy/$name.partial" "$HOME/.shared-deploy/$name"'))
    }

    It 'records nothing with -WhatIf' {
        Set-DeployedRelease -Name 'example' -Release 'v1.2.0' -Connection (Get-TestConnection) -WhatIf
        $script:Sent.Count | Should -Be 0
    }

    It 'throws when the record cannot be written' {
        $script:Answer = Get-RunResult -ExitCode 1 -Line 'mv: cannot move'
        { Set-DeployedRelease -Name 'example' -Release 'v1.2.0' -Connection (Get-TestConnection) } | Should -Throw 'Remote command failed (1)'
    }

    It 'refuses <Name> before anything is sent' -TestCases @(
        @{ Name = 'a record name with a slash'; Call = { Get-DeployedRelease -Name '../example' -Connection (Get-TestConnection) }; Message = "The release record '../example' must be a plain relative name*" }
        @{ Name = 'a record name with a space'; Call = { Set-DeployedRelease -Name 'my app' -Release 'v1' -Connection (Get-TestConnection) }; Message = "The release record 'my app' must be a plain relative name*" }
        @{ Name = 'a release with a space'; Call = { Set-DeployedRelease -Name 'example' -Release 'v1.2.0 rc' -Connection (Get-TestConnection) }; Message = "The release 'v1.2.0 rc' must be a plain relative name*" }
    ) {
        $Call | Should -Throw $Message
        $script:Sent.Count | Should -Be 0
    }
}
