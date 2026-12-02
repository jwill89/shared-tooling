#Requires -Version 7.4
# ci/Merge-CiReport.ps1, run in this process as report.yml runs it, on the run's jobs as the
# API lists them (tests/fixtures/ci-report/jobs.json, or Invoke-CiGitHubApi mocked) and job
# reports written here as Complete-CiReport.ps1 leaves them, in a scratch folder whose path
# holds a space and a letter outside ASCII. The runner's variables are made up and put back
# after, and its step summary is a scratch file.
#
# The jobs: changes passed; lint failed at ESLint, with a report from its runner and another
# report from the same runner named otherwise; ci / web (ubuntu-24.04), a called workflow's
# job in a matrix, failed with a report named web; docs failed with the one report its runner
# left, named docs-check; deploy was cancelled; e2e was skipped; report is still going;
# build failed with only an earlier attempt's report; tests failed with only passed checks;
# and a report from a runner no job names.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../Scratch.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '../../ci/CiReport.psm1') -Force
    $merge = Join-Path $PSScriptRoot '../../ci/Merge-CiReport.ps1'
    $jobsFile = Join-Path $PSScriptRoot '../fixtures/ci-report/jobs.json'
    $scratch = Get-ScratchFolder -Name 'merge-report-test'
    $names = 'GITHUB_REPOSITORY', 'GITHUB_RUN_ID', 'GITHUB_RUN_ATTEMPT', 'GITHUB_SHA', 'GITHUB_REF_NAME', 'GITHUB_EVENT_NAME',
    'GITHUB_SERVER_URL', 'GITHUB_STEP_SUMMARY'
    $saved = Save-Environment -Name $names
    $runUrl = 'https://github.com/owner/app/actions/runs/42'

    # A failed check as Invoke-CiCheck.ps1 records it.
    function Get-FailedCheck {
        param([string] $Name, [string] $Log)
        [ordered]@{
            name = $Name; command = "run $Name"; variables = @{}; directory = '.'; passed = $false; exitCode = 1; seconds = 2.5
            findings = @([ordered]@{ file = 'src/app.ts'; line = 3; column = 7; severity = 'error'; rule = 'no-unused-vars'; message = "'x' is unused" })
            excerpt = @("$Name's last line"); log = $Log
        }
    }

    # A job report folder: job.json, and the logs named.
    function Add-JobReport {
        param([string] $Root, [string] $Folder, [string] $Job, [string] $Runner, [object[]] $Check, [string] $Attempt = '2', [string[]] $Log = @())
        $path = Join-Path $Root $Folder
        $null = New-Item -ItemType Directory -Force -Path (Join-Path $path 'logs')
        [ordered]@{ schema = 1; job = $Job; workflow = 'CI'; runner = $Runner; repository = 'owner/app'; sha = 'abc'; runId = '42'; runAttempt = $Attempt; checks = $Check } |
            ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $path 'job.json')
        foreach ($item in $Log) {
            Set-Content -LiteralPath (Join-Path $path $item) -Value "the whole output of $item"
        }
    }

    $reports = Join-Path $scratch 'job reports'
    Add-JobReport -Root $reports -Folder 'ci-report-lint-1' -Job 'lint' -Runner 'runner-a' -Log 'logs/002-eslint.log' -Check @(
        [ordered]@{ name = 'Prettier'; passed = $true; exitCode = 0; log = $null }
        (Get-FailedCheck -Name 'ESLint' -Log 'logs/002-eslint.log')
        (Get-FailedCheck -Name 'Types' -Log 'logs/003-types.log')
    )
    Add-JobReport -Root $reports -Folder 'ci-report-unrelated-1' -Job 'unrelated' -Runner 'runner-a' -Check @(Get-FailedCheck -Name 'Other' -Log $null)
    Add-JobReport -Root $reports -Folder 'ci-report-web-1' -Job 'web' -Runner 'runner-b' -Log 'logs/001-vitest.log' -Check @(Get-FailedCheck -Name 'Vitest' -Log 'logs/001-vitest.log')
    Add-JobReport -Root $reports -Folder 'ci-report-docs-check-1' -Job 'docs-check' -Runner 'runner-c' -Check @(Get-FailedCheck -Name 'markdownlint' -Log $null)
    Add-JobReport -Root $reports -Folder 'ci-report-build-1' -Job 'build' -Runner 'runner-e' -Attempt '1' -Check @(Get-FailedCheck -Name 'Earlier' -Log $null)
    Add-JobReport -Root $reports -Folder 'ci-report-tests-1' -Job 'tests' -Runner 'runner-f' -Check @([ordered]@{ name = 'Pester'; passed = $true; exitCode = 0; log = $null })
    Add-JobReport -Root $reports -Folder 'ci-report-orphan-1' -Job 'orphan' -Runner 'runner-z' -Check @(Get-FailedCheck -Name 'Mystery' -Log $null)

    # Runs the script in this process; returns every line it printed, the error it stopped
    # with, and what it wrote.
    function Invoke-Merge {
        param([hashtable] $Parameters)
        $lines = [System.Collections.Generic.List[string]]::new()
        $thrown = $null
        try {
            & $merge @Parameters *>&1 | ForEach-Object { $lines.Add("$_") }
        } catch {
            $thrown = "$_"
        }
        $out = $Parameters.OutDirectory
        $json = Join-Path $out 'ci-report.json'
        [pscustomobject]@{
            Output   = $lines -join "`n"
            Thrown   = $thrown
            Report   = if (Test-Path -LiteralPath $json) { Get-Content -Raw -LiteralPath $json | ConvertFrom-Json }
            Markdown = if (Test-Path -LiteralPath (Join-Path $out 'ci-report.md')) { (Get-Content -Raw -LiteralPath (Join-Path $out 'ci-report.md')) -replace "`r`n", "`n" }
        }
    }

    # Whether the text holds each piece, as it is.
    function Test-Holding {
        param([string] $Text, [string[]] $Piece)
        foreach ($item in $Piece) {
            $Text | Should -BeLikeExactly "*$([WildcardPattern]::Escape($item))*"
        }
    }
}

AfterAll {
    Restore-Environment -Saved $saved
    Remove-Module CiReport -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Merge-CiReport.ps1' {
    BeforeEach {
        foreach ($name in $names) {
            Write-EnvironmentVariable -Name $name -Value $null
        }
        $env:GITHUB_REPOSITORY = 'owner/app'
        $env:GITHUB_RUN_ID = '42'
        $env:GITHUB_RUN_ATTEMPT = '2'
        $env:GITHUB_SHA = '0123456789abcdef0123456789abcdef01234567'
        $env:GITHUB_REF_NAME = 'main'
        $env:GITHUB_EVENT_NAME = 'push'
        $env:GITHUB_STEP_SUMMARY = Join-Path $scratch "summary-$([guid]::NewGuid().ToString('N')).md"
        $out = Join-Path $scratch "out $([guid]::NewGuid().ToString('N'))"
    }

    Context 'on the run''s jobs and their reports' {
        BeforeAll {
            foreach ($name in $names) {
                Write-EnvironmentVariable -Name $name -Value $null
            }
            $env:GITHUB_REPOSITORY = 'owner/app'
            $env:GITHUB_RUN_ID = '42'
            $env:GITHUB_RUN_ATTEMPT = '2'
            $env:GITHUB_SHA = '0123456789abcdef0123456789abcdef01234567'
            $env:GITHUB_REF_NAME = 'main'
            $env:GITHUB_EVENT_NAME = 'push'
            $mergedSummary = Join-Path $scratch 'summary-merged.md'
            $env:GITHUB_STEP_SUMMARY = $mergedSummary
            $merged = Join-Path $scratch 'merged out'
            $run = Invoke-Merge -Parameters @{ Path = $reports; OutDirectory = $merged; JobsFile = $jobsFile }
            $byName = @{}
            foreach ($job in $run.Report.jobs) {
                $byName[$job.name] = $job
            }
        }

        It 'merges without an error' {
            $run.Thrown | Should -BeNullOrEmpty -Because $run.Output
        }

        It 'records the run' {
            $report = $run.Report
            "$($report.schema) $($report.repository) $($report.ref) $($report.event) $($report.runId) $($report.runAttempt)" | Should -Be '1 owner/app main push 42 2'
            $report.sha | Should -Be $env:GITHUB_SHA
            $report.runUrl | Should -Be $runUrl
            Get-Content -Raw -LiteralPath (Join-Path $merged 'ci-report.json') | Should -Match '"created": "\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z"'
        }

        It 'lists every finished job and every report left over, failures first, then by name' {
            $run.Report.jobs.name | Should -Be @(
                'build', 'ci / web (ubuntu-24.04)', 'docs', 'lint', 'orphan (runner runner-z)', 'tests', 'unrelated (runner runner-a)'
                'deploy', 'changes', 'e2e'
            )
        }

        It 'matches a report by its runner and name, a called workflow''s job and a matrix''s values included' {
            $byName['lint'].reported | Should -BeTrue
            $byName['lint'].checks.name | Should -Be @('ESLint', 'Types')
            $byName['lint'].checksPassed | Should -Be 1
            $byName['ci / web (ubuntu-24.04)'].checks.name | Should -Be 'Vitest'
        }

        It 'matches the one report a runner left, named otherwise' {
            $byName['docs'].checks.name | Should -Be 'markdownlint'
        }

        It 'lists a report no job took as a failed job of its own, linked to the run' {
            $byName['orphan (runner runner-z)'].conclusion | Should -Be 'failure'
            $byName['orphan (runner runner-z)'].url | Should -Be $runUrl
            $byName['unrelated (runner runner-a)'].checks.name | Should -Be 'Other'
        }

        It 'passes over an earlier attempt''s report' {
            $byName['build'].reported | Should -BeFalse
            $run.Report.jobs.checks.name | Should -Not -Contain 'Earlier'
        }

        It 'names the step each job failed at' {
            $byName['lint'].failedStep | Should -Be 'ESLint'
            $byName['build'].failedStep | Should -Be 'Checkout'
            $byName['deploy'].failedStep | Should -BeNullOrEmpty
        }

        It 'brings each failed check''s log in under its job''s name, and drops a log that isn''t there' {
            $eslint = $byName['lint'].checks | Where-Object name -EQ 'ESLint'
            $eslint.log | Should -Be 'logs/lint/002-eslint.log'
            Get-Content -LiteralPath (Join-Path $merged $eslint.log) | Should -Be 'the whole output of logs/002-eslint.log'
            ($byName['lint'].checks | Where-Object name -EQ 'Types').log | Should -BeNullOrEmpty
            $byName['ci / web (ubuntu-24.04)'].checks[0].log | Should -Be 'logs/ci-web-ubuntu-24-04/001-vitest.log'
        }

        It 'heads the Markdown with the commit, the run, and how many jobs did not pass' {
            $run.Markdown.StartsWith("# CI report`n`n``0123456`` on ``main`` (push), [run 42]($runUrl), ") | Should -BeTrue -Because $run.Markdown
            Test-Holding -Text $run.Markdown -Piece ".`n`n8 of 10 jobs did not pass. Each failed check's whole output is in ``logs/`` beside this file.`n"
        }

        It 'tables every job''s result and the step it failed at' {
            Test-Holding -Text $run.Markdown -Piece @(
                "| Job | Result | Failed at |`n| --- | --- | --- |`n| build | failure | Checkout |`n"
                "| lint | failure | ESLint |`n"
                "| deploy | cancelled |  |`n| changes | success |  |`n| e2e | skipped |  |`n"
            )
        }

        It 'gives each job that didn''t pass a section with its failed checks and their logs' {
            Test-Holding -Text $run.Markdown -Piece @(
                "## lint`n`nIt failed at the step `"ESLint`". [Its log](https://github.com/owner/app/actions/runs/42/job/102).`n`n### Failed: ESLint`n"
                "Its whole output: ``logs/lint/002-eslint.log``."
                "### Failed: Types`n"
                "## deploy`n`nIt ended cancelled. [Its log](https://github.com/owner/app/actions/runs/42/job/105).`n`n"
                "## orphan (runner runner-z)`n`nIt ended failure. [Its log]($runUrl).`n"
            )
            $run.Markdown | Should -Not -BeLikeExactly '*## changes*'
            $run.Markdown | Should -Not -BeLikeExactly '*## e2e*'
        }

        It 'says why a failed job shows no failed check' {
            Test-Holding -Text $run.Markdown -Piece @(
                "## tests`n`nIt failed at the step `"Install`". [Its log](https://github.com/owner/app/actions/runs/42/job/109).`n`nNo check of this job failed, so a step around them did (a checkout, a setup action or an install): its log has the reason.`n"
                "## build`n`nIt failed at the step `"Checkout`". [Its log](https://github.com/owner/app/actions/runs/42/job/108).`n`nThis job sent no report of its checks (its workflow predates the report, or it failed before it could write one): its log has the reason.`n"
            )
        }

        It 'prints the Markdown and writes it to the step summary' {
            $run.Output -replace "`r`n", "`n" | Should -BeExactly $run.Markdown
            (Get-Content -Raw -LiteralPath $mergedSummary) -replace "`r`n", "`n" | Should -BeExactly "$($run.Markdown)`n"
        }
    }

    It 'counts every report on a run''s first attempt, and a report that names no attempt' {
        Write-EnvironmentVariable -Name GITHUB_RUN_ATTEMPT -Value $null
        $run = Invoke-Merge -Parameters @{ Path = $reports; OutDirectory = $out; JobsFile = $jobsFile }
        ($run.Report.jobs | Where-Object name -EQ 'build').checks.name | Should -Be 'Earlier'
    }

    It 'reports the jobs alone when no report was downloaded' {
        $run = Invoke-Merge -Parameters @{ Path = (Join-Path $scratch 'no reports'); OutDirectory = $out; JobsFile = $jobsFile }
        $run.Thrown | Should -BeNullOrEmpty
        @($run.Report.jobs) | Should -HaveCount 8
        $run.Report.jobs.reported | Should -Not -Contain $true
    }

    It 'names an unknown commit, and links the run on the server the runner names' {
        Write-EnvironmentVariable -Name GITHUB_SHA -Value $null
        $env:GITHUB_SERVER_URL = 'https://github.example.com'
        $run = Invoke-Merge -Parameters @{ Path = $reports; OutDirectory = $out; JobsFile = $jobsFile }
        Test-Holding -Text $run.Markdown -Piece '`unknown` on `main` (push), [run 42](https://github.example.com/owner/app/actions/runs/42)'
    }

    It 'writes no summary where the runner gives no file for it' {
        Write-EnvironmentVariable -Name GITHUB_STEP_SUMMARY -Value $null
        $run = Invoke-Merge -Parameters @{ Path = $reports; OutDirectory = $out; JobsFile = $jobsFile }
        $run.Thrown | Should -BeNullOrEmpty
        $run.Markdown | Should -Not -BeNullOrEmpty
    }

    Context 'listing the jobs through GitHub''s API' {
        BeforeAll {
            $fixture = (Get-Content -Raw -LiteralPath $jobsFile | ConvertFrom-Json).jobs
        }

        It 'reads the attempt''s jobs a page at a time until it has them all' {
            Mock Invoke-CiGitHubApi {
                $page = [int]($Path -replace '^.*&page=', '')
                [pscustomobject]@{ total_count = 3; jobs = @($fixture[(($page - 1) * 2)..([Math]::Min(2, $page * 2 - 1))]) }
            }
            $run = Invoke-Merge -Parameters @{ Path = $reports; OutDirectory = $out }
            $run.Thrown | Should -BeNullOrEmpty -Because $run.Output
            Should -Invoke Invoke-CiGitHubApi -Times 2 -Exactly
            Should -Invoke Invoke-CiGitHubApi -Times 1 -Exactly -ParameterFilter { $Path -eq 'repos/owner/app/actions/runs/42/attempts/2/jobs?per_page=100&page=1' }
            $run.Report.jobs.name | Should -Contain 'ci / web (ubuntu-24.04)'
            $run.Report.jobs.name | Should -Not -Contain 'docs'
        }

        It 'asks for the first attempt when the runner names none' {
            Write-EnvironmentVariable -Name GITHUB_RUN_ATTEMPT -Value $null
            Mock Invoke-CiGitHubApi { [pscustomobject]@{ total_count = 1; jobs = @($fixture[0]) } }
            $null = Invoke-Merge -Parameters @{ Path = $reports; OutDirectory = $out }
            Should -Invoke Invoke-CiGitHubApi -Times 1 -Exactly -ParameterFilter { $Path -like '*/runs/42/attempts/1/jobs?*' }
        }

        It 'stops at a page with no jobs, and after five pages' {
            Mock Invoke-CiGitHubApi { [pscustomobject]@{ total_count = 900; jobs = @() } }
            $null = Invoke-Merge -Parameters @{ Path = $reports; OutDirectory = $out }
            Should -Invoke Invoke-CiGitHubApi -Times 1 -Exactly
            Mock Invoke-CiGitHubApi { [pscustomobject]@{ total_count = 900; jobs = @($fixture[0]) } }
            $null = Invoke-Merge -Parameters @{ Path = $reports; OutDirectory = (Join-Path $scratch "five $([guid]::NewGuid().ToString('N'))") }
            Should -Invoke Invoke-CiGitHubApi -Times 6 -Exactly
        }

        It 'stops when the API doesn''t list the jobs' {
            Mock Invoke-CiGitHubApi { throw 'Not Found' }
            $run = Invoke-Merge -Parameters @{ Path = $reports; OutDirectory = $out }
            $run.Thrown | Should -BeExactly "GitHub's API didn't list run 42's jobs (repos/owner/app/actions/runs/42/attempts/2/jobs?per_page=100&page=1): Not Found"
        }
    }
}
