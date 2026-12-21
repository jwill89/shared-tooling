#Requires -Version 7.4
# repo/Invoke-WorkflowAudit.ps1, run in this process on scratch projects whose path holds a
# space and a letter outside ASCII, with stand-ins for uvx, which records its arguments and
# the GH_TOKEN it saw and exits as a case sets, and for gh, which answers `gh auth token`.
# Each case checks the arguments zizmor got, the lines written, and the error it stopped with.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../Scratch.psm1') -Force
    $audit = Join-Path $PSScriptRoot '../../repo/Invoke-WorkflowAudit.ps1'
    $config = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '../../lint/actions/zizmor.yml')).ProviderPath
    $scratch = Get-ScratchFolder -Name 'workflow-audit-test'
    $saved = Save-Environment -Name 'GH_TOKEN'

    $fake = @{}
    function uvx {
        $fake.Arguments = @($args | ForEach-Object { "$_" })
        $fake.Token = $env:GH_TOKEN
        'zizmor ran'
        $global:LASTEXITCODE = $fake.Code
    }
    function gh {
        $fake.AskedGh = $true
        $global:LASTEXITCODE = $fake.GhCode
        $fake.GhToken
    }

    # A project, with a .github folder unless -NoGithub.
    function Initialize-Project {
        param([switch] $NoGithub)
        $project = Join-Path $scratch ([guid]::NewGuid().ToString('N').Substring(0, 8))
        $null = New-Item -ItemType Directory -Force -Path $project
        if (-not $NoGithub) {
            Add-ScratchFile -Repo $project -File @{ '.github/workflows/ci.yml' = "name: CI`n" }
        }
        $project
    }

    # Runs the script in this process; returns every line it wrote and the error it stopped with.
    function Invoke-Audit {
        param([string] $Project, [string] $Version = '1.33.1')
        $lines = [System.Collections.Generic.List[string]]::new()
        $thrown = $null
        try {
            & $audit -Path $Project -Version $Version *>&1 | ForEach-Object { $lines.Add("$_") }
        } catch {
            $thrown = "$_"
        }
        [pscustomobject]@{ Lines = $lines.ToArray(); Thrown = $thrown }
    }
}

AfterAll {
    Restore-Environment -Saved $saved
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Invoke-WorkflowAudit.ps1' {
    BeforeEach {
        $fake.Code = 0
        $fake.GhCode = 0
        $fake.GhToken = 'token-from-gh'
        $fake.AskedGh = $false
        $fake.Arguments = $null
        $fake.Token = $null
        $env:GH_TOKEN = 'token-from-env'
    }

    It 'runs the version asked for over the project''s .github folder, with the shared settings and GH_TOKEN' {
        $project = Initialize-Project
        $run = Invoke-Audit -Project $project
        $run.Thrown | Should -BeNullOrEmpty
        $run.Lines | Should -Be @('zizmor ran')
        $fake.Arguments | Should -Be @('--quiet', 'zizmor@1.33.1', '--config', $config, '--no-progress', '--quiet', (Join-Path $project '.github'))
        $fake.Token | Should -BeExactly 'token-from-env'
        $fake.AskedGh | Should -BeFalse
    }

    It 'takes gh''s token where GH_TOKEN isn''t set, and hands it to zizmor alone' {
        $env:GH_TOKEN = $null
        $run = Invoke-Audit -Project (Initialize-Project)
        $run.Thrown | Should -BeNullOrEmpty
        $fake.Token | Should -BeExactly 'token-from-gh'
        $fake.Arguments | Should -Not -Contain '--offline'
        $env:GH_TOKEN | Should -BeNullOrEmpty
    }

    It 'runs offline, saying so, with no token from either' {
        $env:GH_TOKEN = $null
        $fake.GhCode = 1
        $fake.GhToken = 'not signed in'
        $run = Invoke-Audit -Project (Initialize-Project)
        $run.Thrown | Should -BeNullOrEmpty
        $run.Lines[0] | Should -BeExactly 'No GitHub token (GH_TOKEN, or a gh sign-in), so the audits that ask GitHub are left out.'
        $fake.Arguments | Should -Contain '--offline'
        $fake.Token | Should -BeNullOrEmpty
    }

    It 'fails when zizmor reports findings, pointing at them' {
        $fake.Code = 12
        $project = Initialize-Project
        $run = Invoke-Audit -Project $project
        $run.Thrown | Should -BeExactly "zizmor found problems in $(Join-Path $project '.github') (exit 12): each is listed above, with how to fix it."
    }

    It 'fails when zizmor can''t run, with its exit code' {
        $fake.Code = 2
        $project = Initialize-Project
        $run = Invoke-Audit -Project $project
        $run.Thrown | Should -BeExactly "zizmor 1.33.1 couldn't audit $(Join-Path $project '.github') (exit 2)."
    }

    It 'passes a project with no .github folder, saying so, without running zizmor' {
        $project = Initialize-Project -NoGithub
        $run = Invoke-Audit -Project $project
        $run.Thrown | Should -BeNullOrEmpty
        $run.Lines | Should -Be @("$project has no .github folder, so there is nothing for zizmor to audit.")
        $fake.Arguments | Should -BeNullOrEmpty
    }

    It 'refuses a version that isn''t one' {
        { & $audit -Path (Initialize-Project) -Version 'latest' } | Should -Throw '*latest*'
    }
}
