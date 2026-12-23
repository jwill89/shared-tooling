#Requires -Version 7.4
# repo/Invoke-SecretScan.ps1, run in this process on a scratch folder whose path holds a space
# and a letter outside ASCII, with stand-ins for go (on Windows, where the script runs
# gitleaks with go run) and bash (elsewhere, where it runs ci/go-tool.sh), each recording its
# arguments and exiting as a case sets. Each case checks the arguments gitleaks got and the
# error the script stopped with.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../Scratch.psm1') -Force
    $scan = (Resolve-Path (Join-Path $PSScriptRoot '../../repo/Invoke-SecretScan.ps1')).Path
    $goTool = Join-Path (Split-Path -Parent $scan) '../ci/go-tool.sh'
    $scratch = Get-ScratchFolder -Name 'secret-scan-test'
    $null = New-Item -ItemType Directory -Force -Path $scratch

    $fake = @{}
    function go {
        $fake.Ran = 'go'
        $fake.Arguments = @($args | ForEach-Object { "$_" })
        $global:LASTEXITCODE = $fake.Code
    }
    function bash {
        $fake.Ran = 'bash'
        $fake.Arguments = @($args | ForEach-Object { "$_" })
        $global:LASTEXITCODE = $fake.Code
    }

    # The arguments gitleaks itself gets, after go run's or go-tool.sh's own.
    function Get-GitleaksArgument {
        if ($IsWindows) {
            $fake.Ran | Should -Be 'go'
            $fake.Arguments[0..1] | Should -Be @('run', 'github.com/zricethezav/gitleaks/v8@v8.30.1')
        } else {
            $fake.Ran | Should -Be 'bash'
            $fake.Arguments[0..1] | Should -Be @($goTool, 'github.com/zricethezav/gitleaks/v8@v8.30.1')
        }
        $fake.Arguments[2..($fake.Arguments.Count - 1)]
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
        $fake.Ran = $null
        $fake.Arguments = $null
    }

    It 'reads every commit of the repo, listing what it finds without the value, under the repo''s .gitleaksignore' {
        Invoke-Scan | Should -BeNullOrEmpty
        Get-GitleaksArgument | Should -Be @('git', '--no-banner', '--verbose', '--redact=100', '--gitleaks-ignore-path', $scratch, '--log-level', 'info', $scratch)
    }

    It 'reads only the staged changes with -Staged' {
        Invoke-Scan -Staged | Should -BeNullOrEmpty
        Get-GitleaksArgument | Should -Be @('git', '--no-banner', '--verbose', '--redact=100', '--gitleaks-ignore-path', $scratch, '--pre-commit', '--staged', '--log-level', 'warn', $scratch)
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
