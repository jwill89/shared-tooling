#Requires -Version 7.4
# repo/Utf8Output.psm1, imported into this process: Invoke-Utf8Output's console encoding,
# which it sets for the block and puts back after it, a throw included, and Get-GitOutput on a
# scratch repo whose folder and files have spaces and letters outside ASCII in their names,
# git reading none of this machine's settings. On Windows the console starts each case on code
# page 437, as a console that isn't UTF-8 has it.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../Scratch.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '../../repo/Utf8Output.psm1') -Force
    $pwsh = (Get-Process -Id $PID).Path
    $scratch = Get-ScratchFolder -Name 'utf8-output-test'
    $git = Enter-ScratchGit -Folder $scratch
    $console = [Console]::OutputEncoding
    $cafe = "caf$([char]0xE9).ps1"
    $repo = Initialize-ScratchRepo -Path (Join-Path $scratch "repo $([char]0x65E5)") -File ([ordered]@{
            'top.ps1'          = "'top'`n"
            'sub/deep.ps1'     = "'deep'`n"
            "sub/$cafe"        = "'cafe'`n"
            'notes/readme.txt' = "notes`n"
        })
    $empty = Initialize-ScratchRepo -Path (Join-Path $scratch 'empty')
    # A code page that can't hold the letters the files are named with.
    $narrow = if ($IsWindows) { [Text.Encoding]::GetEncoding(437) } else { [Text.Encoding]::ASCII }
}

AfterAll {
    [Console]::OutputEncoding = $console
    Exit-ScratchGit -Saved $git
    Remove-Module Utf8Output -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Invoke-Utf8Output' {
    BeforeEach {
        [Console]::OutputEncoding = $narrow
    }

    It 'runs the block with the console''s output encoding set to UTF-8' {
        Invoke-Utf8Output { [Console]::OutputEncoding.WebName } | Should -Be 'utf-8'
    }

    It 'puts the console''s encoding back after the block' {
        $null = Invoke-Utf8Output { 'done' }
        [Console]::OutputEncoding.CodePage | Should -Be $narrow.CodePage
    }

    It 'puts the console''s encoding back when the block throws, and lets the error through' {
        { Invoke-Utf8Output { throw 'the block failed' } } | Should -Throw 'the block failed'
        [Console]::OutputEncoding.CodePage | Should -Be $narrow.CodePage
    }

    It 'hands the block its arguments in order' {
        Invoke-Utf8Output -ArgumentList 'first', 2 -ScriptBlock { param($One, $Two) "$One and $Two" } | Should -Be 'first and 2'
    }

    It 'leaves $LASTEXITCODE as the last native command in the block set it' {
        $null = Invoke-Utf8Output { & $pwsh -NoProfile -Command 'exit 3' }
        $LASTEXITCODE | Should -Be 3
    }

    It 'reads a native command''s UTF-8 output whole, letters outside ASCII included' {
        $listed = Invoke-Utf8Output { git -C $repo -c core.quotePath=false ls-files }
        $listed | Should -Contain "sub/$cafe"
    }
}

Describe 'Get-GitOutput' {
    BeforeEach {
        [Console]::OutputEncoding = $narrow
    }

    It 'lists a repo''s files with letters outside ASCII as they are, neither garbled nor quoted' {
        $listed = Get-GitOutput -Path $repo -Argument ls-files
        $listed | Should -Contain "sub/$cafe"
        $listed | Should -HaveCount 4
    }

    It 'runs in the current folder when no path is given' {
        Push-Location -LiteralPath $repo
        try {
            $listed = Get-GitOutput -Argument ls-files, '--', 'notes'
        } finally {
            Pop-Location
        }
        $listed | Should -Be 'notes/readme.txt'
    }

    It 'hands git a pattern as it is, so files in nested folders match it too' {
        # PowerShell off Windows would expand *.ps1 against the current folder's top.ps1.
        Push-Location -LiteralPath $repo
        try {
            $listed = Get-GitOutput -Argument ls-files, '*.ps1'
        } finally {
            Pop-Location
        }
        $listed | Should -Be @("sub/$cafe", 'sub/deep.ps1', 'top.ps1')
    }

    It 'returns nothing, not an empty line, when git prints nothing' {
        $listed = Get-GitOutput -Path $empty -Argument ls-files
        $null -eq $listed | Should -BeTrue
    }

    It 'keeps what git writes to stderr out of the lines' {
        $listed = Get-GitOutput -Path $repo -Argument switch, '--create', "other-$([char]0xE9)"
        $null -eq $listed | Should -BeTrue
        Get-GitOutput -Path $repo -Argument branch, '--show-current' | Should -Be "other-$([char]0xE9)"
    }

    It 'throws with git''s arguments, its exit code and its message when git fails' {
        $notRepo = Join-Path $scratch 'not a repo'
        $null = New-Item -ItemType Directory -Force -Path $notRepo
        { Get-GitOutput -Path $notRepo -Argument status } | Should -Throw "git -C $notRepo -c core.quotePath=false status failed (exit 128): fatal: not a git repository*"
    }

    It 'throws without a message when git fails and says nothing' {
        { Get-GitOutput -Path $repo -Argument rev-parse, '--verify', '--quiet', 'no-such-ref' } |
            Should -Throw "git -C $repo -c core.quotePath=false rev-parse --verify --quiet no-such-ref failed (exit 1)"
    }

    It 'puts the console''s encoding back as it found it' {
        $null = Get-GitOutput -Path $repo -Argument ls-files
        [Console]::OutputEncoding.CodePage | Should -Be $narrow.CodePage
    }
}
