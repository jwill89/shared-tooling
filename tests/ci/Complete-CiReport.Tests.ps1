#Requires -Version 7.4
# ci/Complete-CiReport.ps1, run in this process as a failed job's last step runs it: on report
# folders written here as Invoke-CiCheck.ps1 leaves them, in a scratch folder whose path holds
# a space and a letter outside ASCII, with the job's runner variables made up, and its step
# summary and outputs written to scratch files. Every variable it reads is put back after.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../Scratch.psm1') -Force
    $complete = Join-Path $PSScriptRoot '../../ci/Complete-CiReport.ps1'
    $scratch = Get-ScratchFolder -Name 'complete-report-test'
    $null = New-Item -ItemType Directory -Path $scratch
    $names = 'CI_REPORT_DIR', 'RUNNER_TEMP', 'GITHUB_JOB', 'GITHUB_WORKFLOW', 'RUNNER_NAME', 'GITHUB_REPOSITORY', 'GITHUB_SHA',
    'GITHUB_RUN_ID', 'GITHUB_RUN_ATTEMPT', 'GITHUB_STEP_SUMMARY', 'GITHUB_OUTPUT'
    $saved = Save-Environment -Name $names

    # Runs the script in this process; returns every line it wrote and the error it stopped
    # with, if any.
    function Invoke-Complete {
        param([hashtable] $Parameters = @{})
        $lines = [System.Collections.Generic.List[string]]::new()
        $thrown = $null
        try {
            & $complete @Parameters *>&1 | ForEach-Object { $lines.Add("$_") }
        } catch {
            $thrown = "$_"
        }
        [pscustomobject]@{ Output = $lines -join "`n"; Thrown = $thrown }
    }

    # A report folder holding the checks, each name to whether it passed.
    function Initialize-Report {
        param([System.Collections.IDictionary] $Check = @{})
        $folder = Join-Path $scratch ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path (Join-Path $folder 'checks')
        foreach ($item in $Check.GetEnumerator()) {
            [ordered]@{ name = $item.Key; passed = $item.Value; exitCode = $(if ($item.Value) { 0 } else { 1 }) } |
                ConvertTo-Json | Set-Content -LiteralPath (Join-Path $folder "checks/$($item.Key).json")
        }
        # A JSON file outside checks/ is no check.
        Set-Content -LiteralPath (Join-Path $folder 'other.json') -Value '{ "name": "not a check" }'
        $folder
    }
}

AfterAll {
    Restore-Environment -Saved $saved
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Complete-CiReport.ps1' {
    BeforeEach {
        foreach ($name in $names) {
            Write-EnvironmentVariable -Name $name -Value $null
        }
        $env:GITHUB_JOB = 'web-e2e'
        $env:GITHUB_WORKFLOW = 'CI'
        $env:RUNNER_NAME = 'runner-1'
        $env:GITHUB_REPOSITORY = 'owner/app'
        $env:GITHUB_SHA = '0123456789abcdef0123456789abcdef01234567'
        $env:GITHUB_RUN_ID = '42'
        $env:GITHUB_RUN_ATTEMPT = '2'
        $env:GITHUB_STEP_SUMMARY = Join-Path $scratch "summary-$([guid]::NewGuid().ToString('N')).md"
        $env:GITHUB_OUTPUT = Join-Path $scratch "output-$([guid]::NewGuid().ToString('N')).txt"
    }

    It 'gathers the checks, in their files'' order, into job.json with the job''s details' {
        $folder = Initialize-Report -Check ([ordered]@{ '002-test' = $false; '001-lint' = $true })
        $run = Invoke-Complete -Parameters @{ ReportDirectory = $folder }
        $run.Thrown | Should -BeNullOrEmpty -Because $run.Output
        $job = Get-Content -Raw -LiteralPath (Join-Path $folder 'job.json') | ConvertFrom-Json
        $job.schema | Should -Be 1
        "$($job.job) $($job.workflow) $($job.runner) $($job.repository) $($job.runId) $($job.runAttempt)" | Should -Be 'web-e2e CI runner-1 owner/app 42 2'
        $job.sha | Should -Be $env:GITHUB_SHA
        $job.checks.name | Should -Be @('001-lint', '002-test')
    }

    It 'names the artifact for the job, with a suffix of its own, in the step''s output' {
        $folder = Initialize-Report -Check @{ '001-test' = $false }
        $run = Invoke-Complete -Parameters @{ ReportDirectory = $folder }
        $output = Get-Content -LiteralPath $env:GITHUB_OUTPUT
        $output | Should -Match '^name=ci-report-web-e2e-[0-9a-f]{8}$'
        $run.Output | Should -BeExactly "The job's CI report goes up as $($output -replace '^name=', '')."
    }

    It 'gives the same job two names when it runs twice' {
        $folder = Initialize-Report
        $null = Invoke-Complete -Parameters @{ ReportDirectory = $folder }
        $null = Invoke-Complete -Parameters @{ ReportDirectory = $folder }
        $written = @(Get-Content -LiteralPath $env:GITHUB_OUTPUT)
        $written | Should -HaveCount 2
        $written[0] | Should -Not -Be $written[1]
    }

    It 'leaves the summary alone when a check failed' {
        $folder = Initialize-Report -Check @{ '001-test' = $false }
        $null = Invoke-Complete -Parameters @{ ReportDirectory = $folder }
        Test-Path -LiteralPath $env:GITHUB_STEP_SUMMARY | Should -BeFalse
    }

    It 'says in the summary that the job failed outside its checks when none of them failed' {
        $folder = Initialize-Report -Check @{ '001-lint' = $true }
        $null = Invoke-Complete -Parameters @{ ReportDirectory = $folder }
        Get-Content -Raw -LiteralPath $env:GITHUB_STEP_SUMMARY | Should -BeLikeExactly "### Failed outside its checks*No check of this job failed: a step before them did*"
    }

    It 'makes the folder and an empty report when the job failed before any check' {
        $folder = Join-Path $scratch "never made $([guid]::NewGuid().ToString('N'))"
        $null = Invoke-Complete -Parameters @{ ReportDirectory = $folder }
        $job = Get-Content -Raw -LiteralPath (Join-Path $folder 'job.json') | ConvertFrom-Json
        @($job.checks) | Should -HaveCount 0
        Get-Content -Raw -LiteralPath $env:GITHUB_STEP_SUMMARY | Should -BeLikeExactly '### Failed outside its checks*'
    }

    It 'writes no summary or output where the runner gives no file for them' {
        Write-EnvironmentVariable -Name GITHUB_STEP_SUMMARY -Value $null
        Write-EnvironmentVariable -Name GITHUB_OUTPUT -Value $null
        $folder = Initialize-Report
        $run = Invoke-Complete -Parameters @{ ReportDirectory = $folder }
        $run.Thrown | Should -BeNullOrEmpty
        $run.Output | Should -BeLikeExactly "The job's CI report goes up as ci-report-web-e2e-*."
    }

    It 'finds the folder in CI_REPORT_DIR' {
        $env:CI_REPORT_DIR = Initialize-Report -Check @{ '001-test' = $false }
        $null = Invoke-Complete
        Test-Path -LiteralPath (Join-Path $env:CI_REPORT_DIR 'job.json') | Should -BeTrue
    }

    It 'finds the folder in the runner''s temp folder' {
        $env:RUNNER_TEMP = Join-Path $scratch "temp $([guid]::NewGuid().ToString('N'))"
        $null = Invoke-Complete
        Test-Path -LiteralPath (Join-Path $env:RUNNER_TEMP 'ci-report/job.json') | Should -BeTrue
    }

    It 'stops when it has no folder to report in' {
        $run = Invoke-Complete
        $run.Thrown | Should -BeExactly 'No report folder: give -ReportDirectory, or set CI_REPORT_DIR outside a runner.'
    }
}
