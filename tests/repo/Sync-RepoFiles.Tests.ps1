#Requires -Version 7.4
# repo/Sync-RepoFiles.ps1, run in this process on scratch git repos whose path holds a space
# and a letter outside ASCII, each holding the .editorconfig, .gitattributes, CLAUDE.md and
# AGENTS.md a case needs, and once with -Check on this repo itself, as its docs check runs it.
# Each case checks the exit code, the warnings, and what is on disk after, the pre-commit hook
# in the clone's hooks folder among it; the hook itself runs in bash where there is one.

BeforeDiscovery {
    Import-Module (Join-Path $PSScriptRoot '../Scratch.psm1') -Force
    $noBash = -not (Find-Bash)
}

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../Scratch.psm1') -Force
    $source = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '../..')).ProviderPath
    $sync = Join-Path $source 'repo/Sync-RepoFiles.ps1'
    $scratch = Get-ScratchFolder -Name 'repo-files-test'
    $git = Enter-ScratchGit -Folder $scratch
    $saved = Save-Environment -Name 'GITHUB_ACTIONS'
    Write-EnvironmentVariable -Name 'GITHUB_ACTIONS' -Value $null
    $marker = '# ---- project: lines below this one are this repo''s own ----'
    $shared = @{}
    foreach ($name in 'editorconfig', 'gitattributes') {
        $shared[$name] = (Get-Content -Raw -LiteralPath (Join-Path $source "repo/$name")) -replace "`r`n", "`n"
    }

    # The CLAUDE.md a repo at the path should have, importing this repo's standards by their
    # path from it.
    function Get-ClaudeForm {
        param([string] $Repo)
        $standards = [IO.Path]::GetRelativePath($Repo, (Join-Path $source 'standards/README.md')) -replace '\\', '/'
        "# CLAUDE.md`n`nKeep this project's rules in AGENTS.md, not here.`n`n@AGENTS.md`n@$standards`n"
    }

    # A repo holding the files given, AGENTS.md among them unless -NoAgents.
    function Initialize-Repo {
        param([System.Collections.IDictionary] $File = @{}, [switch] $NoAgents)
        $repo = Join-Path $scratch ([guid]::NewGuid().ToString('N').Substring(0, 8))
        $null = New-Item -ItemType Directory -Path $repo
        Invoke-Checked { git init -q $repo }
        $all = [ordered]@{}
        if (-not $NoAgents) {
            $all['AGENTS.md'] = "# AGENTS.md`n"
        }
        foreach ($item in $File.GetEnumerator()) {
            $all[$item.Key] = $item.Value
        }
        foreach ($item in $all.GetEnumerator()) {
            [IO.File]::WriteAllText((Join-Path $repo $item.Key), $item.Value)
        }
        $repo
    }

    # Runs the script in this process; returns its exit code, every line it wrote, and the
    # error it stopped with.
    function Invoke-Sync {
        param([hashtable] $Parameters)
        $lines = [System.Collections.Generic.List[string]]::new()
        $thrown = $null
        Set-Variable -Name LASTEXITCODE -Value 0 -Scope Global
        try {
            & $sync @Parameters *>&1 | ForEach-Object { $lines.Add("$_") }
        } catch {
            $thrown = "$_"
        }
        [pscustomobject]@{ Code = $LASTEXITCODE; Lines = $lines.ToArray(); Output = $lines -join "`n"; Thrown = $thrown }
    }

    # A file's text with LF endings.
    function Read-Text {
        param([string] $Path)
        [IO.File]::ReadAllText($Path)
    }

    # Where the repo's pre-commit hook goes.
    function Get-HookPath {
        param([string] $Repo)
        Join-Path $Repo '.git/hooks/pre-commit'
    }
}

AfterAll {
    Restore-Environment -Saved $saved
    Exit-ScratchGit -Saved $git
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Sync-RepoFiles.ps1' {
    It 'writes both files and CLAUDE.md into a repo that has none' {
        $repo = Initialize-Repo
        $run = Invoke-Sync -Parameters @{ Path = $repo }
        $run.Thrown | Should -BeNullOrEmpty -Because $run.Output
        $run.Code | Should -Be 0 -Because $run.Output
        $run.Lines | Should -Be @('Wrote .editorconfig', 'Wrote .gitattributes', 'Wrote CLAUDE.md', 'Wrote the pre-commit hook')
        Read-Text (Join-Path $repo '.editorconfig') | Should -BeExactly ($shared.editorconfig.TrimEnd("`n") + "`n`n$marker`n")
        Read-Text (Join-Path $repo '.gitattributes') | Should -BeExactly ($shared.gitattributes.TrimEnd("`n") + "`n`n$marker`n")
        Read-Text (Join-Path $repo 'CLAUDE.md') | Should -BeExactly (Get-ClaudeForm -Repo $repo)
    }

    It 'replaces the shared part and keeps the repo''s own lines below the marker, with LF endings' {
        $repo = Initialize-Repo -File @{ '.editorconfig' = "root = true`r`n# an old shared line`r`n`r`n$marker`r`n`r`n[*.cs]`r`nindent_size = 4`r`n" }
        $null = Invoke-Sync -Parameters @{ Path = $repo }
        Read-Text (Join-Path $repo '.editorconfig') | Should -BeExactly ($shared.editorconfig.TrimEnd("`n") + "`n`n$marker`n[*.cs]`nindent_size = 4`n")
    }

    It 'ends the repo''s own lines with a newline when they lack one' {
        $repo = Initialize-Repo -File @{ '.gitattributes' = "$marker`n*.bin binary" }
        $null = Invoke-Sync -Parameters @{ Path = $repo }
        Read-Text (Join-Path $repo '.gitattributes') | Should -BeExactly ($shared.gitattributes.TrimEnd("`n") + "`n`n$marker`n*.bin binary`n")
    }

    It 'says what is current and writes nothing more' {
        $repo = Initialize-Repo
        $null = Invoke-Sync -Parameters @{ Path = $repo }
        $run = Invoke-Sync -Parameters @{ Path = $repo }
        $run.Code | Should -Be 0
        $run.Lines | Should -Be @('.editorconfig is current', '.gitattributes is current', 'CLAUDE.md is current', 'The pre-commit hook is current')
    }

    It 'writes a pre-commit hook that runs the staged secret scan through task, with LF endings' {
        $repo = Initialize-Repo
        $null = Invoke-Sync -Parameters @{ Path = $repo }
        $hook = Read-Text (Get-HookPath -Repo $repo)
        $hook | Should -BeLikeExactly "#!/bin/sh`n*"
        $hook | Should -BeLikeExactly "*`nexec task --silent shared:secrets:staged`n"
        $hook | Should -Not -BeLikeExactly "*`r*"
        if (-not $IsWindows) {
            [IO.File]::GetUnixFileMode((Get-HookPath -Repo $repo)) | Should -BeExactly ([IO.UnixFileMode]'UserRead, UserWrite, UserExecute, GroupRead, GroupExecute, OtherRead, OtherExecute')
        }
    }

    It 'rewrites a pre-commit hook it wrote that has since changed' {
        $repo = Initialize-Repo
        $null = Invoke-Sync -Parameters @{ Path = $repo }
        [IO.File]::WriteAllText((Get-HookPath -Repo $repo), "#!/bin/sh`n# Written by shared-tooling's task shared:repo:sync, which rewrites it: an older one.`nexit 0`n")
        $run = Invoke-Sync -Parameters @{ Path = $repo }
        $run.Code | Should -Be 0 -Because $run.Output
        $run.Lines | Should -Contain 'Wrote the pre-commit hook'
        Read-Text (Get-HookPath -Repo $repo) | Should -BeLikeExactly '*shared:secrets:staged*'
    }

    It 'leaves a pre-commit hook of the repo''s own alone and fails, saying what it should run' {
        $repo = Initialize-Repo
        $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent (Get-HookPath -Repo $repo))
        [IO.File]::WriteAllText((Get-HookPath -Repo $repo), "#!/bin/sh`necho ours`n")
        $run = Invoke-Sync -Parameters @{ Path = $repo }
        $run.Code | Should -Be 1
        $run.Output | Should -BeLikeExactly "*pre-commit is a hook of the repo's own, so the shared one, which runs gitleaks over each commit, isn't installed. Have that hook run ?task --silent shared:secrets:staged? too.*"
        Read-Text (Get-HookPath -Repo $repo) | Should -BeExactly "#!/bin/sh`necho ours`n"
    }

    It 'lets the commit through with a warning where task is not installed' -Skip:$noBash {
        $repo = Initialize-Repo
        $null = Invoke-Sync -Parameters @{ Path = $repo }
        $bash = Find-Bash
        # PATH holds only the folder of bash itself, which has no task. It is the process's,
        # so the suites after this one would be without it too.
        $savedPath = $env:PATH
        try {
            $env:PATH = Split-Path -Parent $bash
            $output = & $bash (Get-HookPath -Repo $repo) 2>&1
            $code = $LASTEXITCODE
        } finally { $env:PATH = $savedPath }
        $code | Should -Be 0
        "$output" | Should -BeLikeExactly "*pre-commit: task isn't on PATH, so this commit wasn't checked for secrets; CI checks it after the push.*"
    }

    It 'leaves a file with no marker alone and fails, saying where the marker goes' {
        $repo = Initialize-Repo -File @{ '.editorconfig' = "root = true`n" }
        $run = Invoke-Sync -Parameters @{ Path = $repo }
        $run.Code | Should -Be 1
        $run.Output | Should -BeLikeExactly "*$(Join-Path $repo '.editorconfig') has no project marker. Add this line at its end, move the repo's own lines below it, and sync again:*$marker*"
        Read-Text (Join-Path $repo '.editorconfig') | Should -BeExactly "root = true`n"
        Test-Path -LiteralPath (Join-Path $repo '.gitattributes') | Should -BeTrue
    }

    It 'reports a CLAUDE.md that differs, with the form to write, and never rewrites it' {
        $repo = Initialize-Repo -File @{ 'CLAUDE.md' = "# CLAUDE.md`n`nRules of our own.`n" }
        $run = Invoke-Sync -Parameters @{ Path = $repo }
        $run.Code | Should -Be 1
        $run.Output | Should -BeLikeExactly "*$(Join-Path $repo 'CLAUDE.md') isn't in the standard form. Move anything else it says into AGENTS.md, and make it exactly:*"
        $run.Output | Should -BeLikeExactly "*@AGENTS.md`n@*standards/README.md*"
        Read-Text (Join-Path $repo 'CLAUDE.md') | Should -BeExactly "# CLAUDE.md`n`nRules of our own.`n"
    }

    It 'takes a CLAUDE.md in the standard form with CRLF endings and blank lines after it as current' {
        $repo = Initialize-Repo
        $form = Get-ClaudeForm -Repo $repo
        $null = Invoke-Sync -Parameters @{ Path = $repo }
        [IO.File]::WriteAllText((Join-Path $repo 'CLAUDE.md'), ($form -replace "`n", "`r`n") + "`r`n`r`n")
        $run = Invoke-Sync -Parameters @{ Path = $repo }
        $run.Code | Should -Be 0
        $run.Lines | Should -Contain 'CLAUDE.md is current'
    }

    It 'fails when AGENTS.md, which CLAUDE.md imports, is missing' {
        $repo = Initialize-Repo -NoAgents
        $run = Invoke-Sync -Parameters @{ Path = $repo }
        $run.Code | Should -Be 1
        $run.Output | Should -BeLikeExactly "*$(Join-Path $repo 'AGENTS.md') is missing, and CLAUDE.md imports it*"
    }

    Context 'with -Check' {
        It 'fails without writing anything when a copy differs or CLAUDE.md is missing' {
            $repo = Initialize-Repo -File @{ '.editorconfig' = "root = true`n`n$marker`n" }
            $run = Invoke-Sync -Parameters @{ Path = $repo; Check = $true }
            $run.Code | Should -Be 1
            $run.Output | Should -BeLikeExactly "*$(Join-Path $repo '.editorconfig') differs from shared-tooling/repo/editorconfig; run Sync-RepoFiles.ps1 and commit the result.*"
            $run.Output | Should -BeLikeExactly "*$(Join-Path $repo '.gitattributes') differs from shared-tooling/repo/gitattributes*"
            $run.Output | Should -BeLikeExactly "*$(Join-Path $repo 'CLAUDE.md') is missing; run Sync-RepoFiles.ps1, which writes it, and commit the result.*"
            Read-Text (Join-Path $repo '.editorconfig') | Should -BeExactly "root = true`n`n$marker`n"
            Test-Path -LiteralPath (Join-Path $repo '.gitattributes') | Should -BeFalse
            Test-Path -LiteralPath (Join-Path $repo 'CLAUDE.md') | Should -BeFalse
        }

        It 'fails when the clone has no pre-commit hook, writing none, and leaves the hook alone in CI' {
            $repo = Initialize-Repo
            $null = Invoke-Sync -Parameters @{ Path = $repo }
            Remove-Item -LiteralPath (Get-HookPath -Repo $repo)
            $run = Invoke-Sync -Parameters @{ Path = $repo; Check = $true }
            $run.Code | Should -Be 1
            $run.Output | Should -BeLikeExactly "*This clone's pre-commit hook, which runs gitleaks over each commit, is missing; run task shared:repo:sync, which writes it.*"
            Test-Path -LiteralPath (Get-HookPath -Repo $repo) | Should -BeFalse
            $env:GITHUB_ACTIONS = 'true'
            try {
                $run = Invoke-Sync -Parameters @{ Path = $repo; Check = $true }
            } finally {
                $env:GITHUB_ACTIONS = $null
            }
            $run.Code | Should -Be 0 -Because $run.Output
            $run.Output | Should -Not -BeLikeExactly '*pre-commit*'
        }

        It 'passes a repo that is current' {
            $repo = Initialize-Repo
            $null = Invoke-Sync -Parameters @{ Path = $repo }
            $run = Invoke-Sync -Parameters @{ Path = $repo; Check = $true }
            $run.Code | Should -Be 0 -Because $run.Output
            $run.Output | Should -Not -BeLikeExactly '*differs*'
        }

        It 'passes this repo, whose CLAUDE.md imports standards/README.md from its own root' {
            # As CI checks it: whether this clone has the hook is this machine's own matter.
            $env:GITHUB_ACTIONS = 'true'
            try {
                $run = Invoke-Sync -Parameters @{ Path = $source; Check = $true }
            } finally {
                $env:GITHUB_ACTIONS = $null
            }
            $run.Code | Should -Be 0 -Because $run.Output
            $run.Lines | Should -Contain 'CLAUDE.md is current'
        }
    }

    It 'stops when no path is given outside a submodule' {
        (Invoke-Sync -Parameters @{}).Thrown | Should -BeExactly 'Not inside a submodule; pass -Path with the repo to sync.'
    }
}
