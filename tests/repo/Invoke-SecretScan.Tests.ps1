#Requires -Version 7.6
# repo/Invoke-SecretScan.ps1, run in this process on a scratch folder whose path holds a space
# and a letter outside ASCII, with stand-ins for Install-GoTool, recording the build it is
# asked for, and for the gitleaks it returns, recording its arguments and exiting as a case
# sets. Each case checks both and the error the script stopped with.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../Scratch.psm1') -Force
    $scan = (Resolve-Path (Join-Path $PSScriptRoot '../../repo/Invoke-SecretScan.ps1')).Path
    $scratch = Get-ScratchFolder -Name 'secret-scan-test'
    $null = New-Item -ItemType Directory -Force -Path $scratch

    $fake = @{}
    function Install-GoTool {
        param([string]$Name, [string]$Program, [string]$Package, [string]$Version)
        $fake.Asked = "$Name, $Program from $Package@$Version"
        'Invoke-GitleaksBuild'
    }
    function Invoke-GitleaksBuild {
        $fake.Arguments = @($args | ForEach-Object { "$_" })
        $global:LASTEXITCODE = $fake.Code
    }

    # Runs the script in this process; returns the error it stopped with.
    function Invoke-Scan {
        param([switch] $Staged)
        try {
            & $scan -Path $scratch -Version 8.30.1 -Staged:$Staged
        } catch {
            return "$_"
        }
    }
}

AfterAll {
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Invoke-SecretScan.ps1' {
    BeforeEach {
        $fake.Code = 0
        $fake.Asked = $null
        $fake.Arguments = $null
    }

    It 'reads every commit of the repo, listing what it finds without the value, under the repo''s .gitleaksignore' {
        Invoke-Scan | Should -BeNullOrEmpty
        $fake.Arguments | Should -Be @('git', '--no-banner', '--verbose', '--redact=100', '--gitleaks-ignore-path', $scratch, '--log-level', 'info', $scratch)
    }

    It 'runs the build of the release given' {
        Invoke-Scan | Should -BeNullOrEmpty
        $fake.Asked | Should -BeExactly 'gitleaks, gitleaks from github.com/zricethezav/gitleaks/v8@v8.30.1'
    }

    It 'reads only the staged changes with -Staged' {
        Invoke-Scan -Staged | Should -BeNullOrEmpty
        $fake.Arguments | Should -Be @('git', '--no-banner', '--verbose', '--redact=100', '--gitleaks-ignore-path', $scratch, '--pre-commit', '--staged', '--log-level', 'warn', $scratch)
    }

    It 'fails when gitleaks does, saying what to do with <Name>' -ForEach @(
        @{ Name = 'the history'; Staged = $false; What = "{scratch}'s history" }
        @{ Name = 'the staged changes'; Staged = $true; What = 'the staged changes' }
    ) {
        $fake.Code = 1
        $thrown = Invoke-Scan -Staged:$Staged
        $thrown | Should -BeExactly "gitleaks found a secret in $($What.Replace('{scratch}', $scratch)), or couldn't run (exit 1); what it found is above, without the value. A real secret comes out and is changed where it is used; a value that is no secret goes in .gitleaksignore by its fingerprint, with a comment saying why."
    }

    It 'refuses a version that isn''t one' {
        { & $scan -Path $scratch -Version 'v8.30.1' } | Should -Throw '*v8.30.1*'
    }
}
