#Requires -Version 7.4
# test/pwsh/Invoke-PesterSuite.ps1 on scratch repos, each run in a pwsh of its own, since Pester
# can't run inside the Pester running this suite: which suites it finds (new ones included,
# ignored ones never), a repo with none, failing suites, tags, the coverage floor met and
# missed over the repo's code but not its suites' helpers, and a Pester version that isn't
# installed.

BeforeAll {
    $runner = Join-Path $PSScriptRoot '../../../test/pwsh/Invoke-PesterSuite.ps1'
    $pwsh = (Get-Process -Id $PID).Path
    $version = '5.9.1'
    $scratch = Join-Path ([System.IO.Path]::GetTempPath()) ('pester-suite-test-{0}' -f [guid]::NewGuid())

    # A repo of its own: lib.ps1 with two branches, a suite that runs one of them, a helper
    # module under tests/, a suite tagged Slow, and a suite git ignores, which would fail.
    function Initialize-Repo {
        param([string]$Name, [switch]$Empty, [switch]$Failing)
        $repo = Join-Path $scratch $Name
        $null = New-Item -ItemType Directory -Path (Join-Path $repo 'tests')
        $null = git -C $repo init --quiet 2>&1
        if ($Empty) { return $repo }
        Set-Content -LiteralPath (Join-Path $repo 'lib.ps1') -Value @'
function Get-Answer {
    param([switch]$Other)
    if ($Other) {
        $first = 'other'
        $second = $first.ToUpper()
        return $second
    }
    'answer'
}
'@
        Set-Content -LiteralPath (Join-Path $repo 'tests/Helper.psm1') -Value 'function Get-Helped { 1; 2; 3; 4; 5; 6; 7; 8 }'
        $want = if ($Failing) { 'wrong' } else { 'answer' }
        Set-Content -LiteralPath (Join-Path $repo 'tests/lib.Tests.ps1') -Value @"
BeforeAll { . (Join-Path `$PSScriptRoot '../lib.ps1'); Import-Module (Join-Path `$PSScriptRoot 'Helper.psm1') }
Describe 'Get-Answer' { It 'answers' { Get-Answer | Should -Be '$want'; Get-Helped | Should -HaveCount 8 } }
"@
        Set-Content -LiteralPath (Join-Path $repo 'tests/slow.Tests.ps1') -Value "Describe 'slow' -Tag Slow { It 'fails' { 1 | Should -Be 2 } }"
        Set-Content -LiteralPath (Join-Path $repo 'tests/ignored.Tests.ps1') -Value "Describe 'ignored' { It 'fails' { 1 | Should -Be 2 } }"
        Set-Content -LiteralPath (Join-Path $repo '.gitignore') -Value 'tests/ignored.Tests.ps1'
        $repo
    }
    function Invoke-Runner {
        param([string]$Repo, [string[]]$Argument)
        $out = & $pwsh -NoProfile -File $runner -Path $Repo @Argument 2>&1
        # Without its colors, and with an error's message, wrapped onto lines that start with |
        # at the console's width, joined back into one line.
        $text = (($out | ForEach-Object { "$_" }) -join "`n") -replace '\x1b\[[0-9;]*m', '' -replace '\r?\n\s*\|\s?', ' '
        [pscustomobject]@{ Code = $LASTEXITCODE; Text = $text }
    }
}

AfterAll {
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Invoke-PesterSuite.ps1' {
    It 'passes a repo with no suites, saying so' {
        $r = Invoke-Runner -Repo (Initialize-Repo -Name 'empty' -Empty) -Argument '-PesterVersion', $version
        $r.Code | Should -Be 0 -Because $r.Text
        $r.Text | Should -Match 'No Pester suites \(\*\.Tests\.ps1\); nothing to run\.'
    }

    It 'fails a repo with no suites when a floor is set' {
        $r = Invoke-Runner -Repo (Initialize-Repo -Name 'empty-floor' -Empty) -Argument '-PesterVersion', $version, '-CoverageFloor', '10'
        $r.Code | Should -Not -Be 0
        $r.Text | Should -Match 'No Pester suites \(\*\.Tests\.ps1\) to hold to the 10% floor'
    }

    It 'runs the suites git would add, leaving out an ignored one and those a tag excludes' {
        $r = Invoke-Runner -Repo (Initialize-Repo -Name 'tags') -Argument '-PesterVersion', $version, '-ExcludeTag', 'Slow'
        $r.Code | Should -Be 0 -Because $r.Text
        $r.Text | Should -Match 'Tests Passed: 1, Failed: 0'
    }

    It 'fails when a suite fails' {
        $r = Invoke-Runner -Repo (Initialize-Repo -Name 'failing' -Failing) -Argument '-PesterVersion', $version, '-ExcludeTag', 'Slow'
        $r.Code | Should -Be 1
        $r.Text | Should -Match 'Failed: 1'
    }

    It 'runs only the suites a tag picks' {
        $r = Invoke-Runner -Repo (Initialize-Repo -Name 'pick') -Argument '-PesterVersion', $version, '-Tag', 'Slow'
        $r.Code | Should -Be 1
        $r.Text | Should -Match 'Tests Passed: 0, Failed: 1'
    }

    It 'counts the repo''s code for the floor, not its suites'' helpers, and passes at or over it' {
        $r = Invoke-Runner -Repo (Initialize-Repo -Name 'floor') -Argument '-PesterVersion', $version, '-ExcludeTag', 'Slow', '-CoverageFloor', '40'
        $r.Code | Should -Be 0 -Because $r.Text
        $r.Text | Should -Match 'Coverage: 40% of 5 commands in 1 files; the floor is 40%\.'
    }

    It 'fails under the floor, saying what to do' {
        $r = Invoke-Runner -Repo (Initialize-Repo -Name 'under') -Argument '-PesterVersion', $version, '-ExcludeTag', 'Slow', '-CoverageFloor', '41'
        $r.Code | Should -Be 1
        $r.Text | Should -Match 'Coverage is under the floor: add tests'
    }

    It 'refuses a Pester version that is not installed, with the command that installs it' {
        $r = Invoke-Runner -Repo (Initialize-Repo -Name 'version') -Argument '-PesterVersion', '5.0.0'
        $r.Code | Should -Not -Be 0
        $r.Text | Should -Match 'Pester 5\.0\.0 is not installed: Install-PSResource Pester -Version 5\.0\.0 -Scope CurrentUser'
    }
}
