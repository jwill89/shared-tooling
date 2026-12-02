#Requires -Version 7.4
# ci/Get-CiReport.ps1, run in this process from a scratch repo whose path holds a space and a
# letter outside ASCII, git reading none of this machine's settings. gh is a stand-in that
# answers as GitHub would: the branch's runs as gh run list prints them, a report downloaded
# by writing ci-report.md where gh run download would, and a failed run's log. Each case
# checks what it asked gh, what it printed, and how it ended.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../Scratch.psm1') -Force
    $report = Join-Path $PSScriptRoot '../../ci/Get-CiReport.ps1'
    $scratch = Get-ScratchFolder -Name 'ci-report-read-test'
    $git = Enter-ScratchGit -Folder $scratch
    $repo = Initialize-ScratchRepo -Path (Join-Path $scratch 'repo') -File @{ 'README.md' = "# App`n" }
    $sha = '0123456789abcdef0123456789abcdef01234567'

    # What the gh stand-in answers, and each call it was given.
    $fake = @{}
    function gh {
        $fake.Calls.Add($args -join ' ')
        $global:LASTEXITCODE = 0
        switch ("$($args[0]) $($args[1])") {
            'run list' {
                $global:LASTEXITCODE = $fake.ListCode
                $fake.List | ConvertTo-Json -AsArray -Depth 3
            }
            'run download' {
                $dir = $args[[array]::IndexOf($args, '--dir') + 1]
                if ($fake.Report) {
                    $null = New-Item -ItemType Directory -Force -Path $dir
                    Set-Content -LiteralPath (Join-Path $dir 'ci-report.md') -Value $fake.Report
                    Set-Content -LiteralPath (Join-Path $dir 'ci-report.json') -Value '{}'
                }
                $global:LASTEXITCODE = $fake.DownloadCode
            }
            'run view' {
                $global:LASTEXITCODE = $fake.ViewCode
                $fake.Log
            }
        }
    }

    # A run as gh run list gives it.
    function Get-Run {
        param([long] $Id, [string] $Status = 'completed', [string] $Conclusion = 'success')
        [ordered]@{
            databaseId   = $Id
            status       = $Status
            conclusion   = $Conclusion
            headSha      = $sha
            displayTitle = "Commit $Id"
            url          = "https://github.com/owner/app/actions/runs/$Id"
            createdAt    = '2026-12-01T10:00:00Z'
        }
    }

    # Runs the script in this process from the repo; returns its exit code, every line it
    # printed, and the error it stopped with.
    function Invoke-Report {
        param([hashtable] $Parameters = @{})
        $lines = [System.Collections.Generic.List[string]]::new()
        $thrown = $null
        Set-Variable -Name LASTEXITCODE -Value 0 -Scope Global
        Push-Location -LiteralPath $repo
        try {
            & $report @Parameters *>&1 | ForEach-Object { $lines.Add("$_") }
        } catch {
            $thrown = "$_"
        } finally {
            Pop-Location
        }
        [pscustomobject]@{ Code = $LASTEXITCODE; Lines = $lines.ToArray(); Output = $lines -join "`n"; Thrown = $thrown }
    }
}

AfterAll {
    Exit-ScratchGit -Saved $git
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Get-CiReport.ps1' {
    BeforeEach {
        Invoke-Checked { git -C $repo checkout --quiet main }
        $fake.Calls = [System.Collections.Generic.List[string]]::new()
        $fake.List = @()
        $fake.ListCode = 0
        $fake.Report = "# CI report`n`n1 of 3 jobs did not pass."
        $fake.DownloadCode = 0
        $fake.Log = @()
        $fake.ViewCode = 0
        # A run ID of its own, so its default download folder is too.
        $id = Get-Random -Minimum 100000000 -Maximum 999999999
        $default = Join-Path ([IO.Path]::GetTempPath()) "ci-report-$id"
    }

    AfterEach {
        Remove-Item -LiteralPath $default -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'reports the branch''s latest finished run that passed in one line, naming a newer one still going' {
        $fake.List = @((Get-Run -Id ($id + 1) -Status 'in_progress' -Conclusion ''), (Get-Run -Id $id))
        $run = Invoke-Report
        $run.Thrown | Should -BeNullOrEmpty -Because $run.Output
        $run.Code | Should -Be 0
        $fake.Calls | Should -Be 'run list --workflow ci.yml --branch main --limit 20 --json databaseId,status,conclusion,headSha,displayTitle,url,createdAt'
        $run.Lines | Should -Be @(
            "A newer run is still going: https://github.com/owner/app/actions/runs/$($id + 1)"
            "The latest finished CI run on main passed: 0123456, Commit $id (https://github.com/owner/app/actions/runs/$id)."
        )
    }

    It 'reads the runs of the branch checked out, its name as it is' {
        $branch = "feature/r$([char]0xE9)sum$([char]0xE9)"
        Invoke-Checked { git -C $repo checkout --quiet -B $branch }
        $fake.List = @(Get-Run -Id $id)
        $run = Invoke-Report
        $fake.Calls[0] | Should -BeLikeExactly "run list --workflow ci.yml --branch $branch *"
        $run.Output | Should -BeLikeExactly "The latest finished CI run on $branch passed:*"
    }

    It 'reads the runs of the branch and workflow given' {
        $fake.List = @(Get-Run -Id $id)
        $null = Invoke-Report -Parameters @{ Branch = 'release'; Workflow = 'e2e.yml' }
        $fake.Calls[0] | Should -BeLikeExactly 'run list --workflow e2e.yml --branch release *'
    }

    It 'stops when no branch is checked out' {
        Invoke-Checked { git -C $repo checkout --quiet --detach HEAD }
        (Invoke-Report).Thrown | Should -BeExactly 'No branch is checked out here; pass -Branch or -Run.'
    }

    It 'stops when gh can''t list the runs' {
        $fake.ListCode = 1
        (Invoke-Report).Thrown | Should -BeExactly "gh couldn't list the ci.yml runs of main."
    }

    It 'stops when the branch has no finished run' {
        $fake.List = @(Get-Run -Id $id -Status 'queued' -Conclusion '')
        (Invoke-Report -Parameters @{ Workflow = 'e2e.yml' }).Thrown | Should -BeExactly 'main has no finished e2e.yml run.'
    }

    It 'prints a failed run''s report and the folder its files are in, emptied of an earlier download first' {
        $null = New-Item -ItemType Directory -Force -Path $default
        Set-Content -LiteralPath (Join-Path $default 'stale.md') -Value 'from before'
        $fake.List = @(Get-Run -Id $id -Conclusion 'failure')
        $run = Invoke-Report
        $run.Thrown | Should -BeNullOrEmpty -Because $run.Output
        $fake.Calls[1] | Should -Be "run download $id --name ci-report --dir $default"
        $run.Lines | Should -Be @(
            "The latest finished CI run on main ended failure: 0123456, Commit $id (https://github.com/owner/app/actions/runs/$id)."
            ''
            '# CI report'
            ''
            '1 of 3 jobs did not pass.'
            ''
            "The report's JSON and each failed check's whole output: $default"
        )
        Test-Path -LiteralPath (Join-Path $default 'stale.md') | Should -BeFalse
    }

    It 'reads the run given without listing the branch''s runs' {
        $run = Invoke-Report -Parameters @{ Run = "$id" }
        $fake.Calls | Should -Be "run download $id --name ci-report --dir $default"
        $run.Lines[0] | Should -Be ''
        $run.Lines[1] | Should -Be '# CI report'
    }

    It 'downloads into the folder given when it is empty' {
        $out = Join-Path $scratch "out $([guid]::NewGuid().ToString('N'))"
        $null = New-Item -ItemType Directory -Path $out
        $run = Invoke-Report -Parameters @{ Run = "$id"; OutDirectory = $out }
        $run.Lines[-1] | Should -Be "The report's JSON and each failed check's whole output: $out"
        Test-Path -LiteralPath (Join-Path $out 'ci-report.md') | Should -BeTrue
    }

    It 'refuses a folder given that isn''t empty, and leaves what is in it' {
        $out = Join-Path $scratch "full $([guid]::NewGuid().ToString('N'))"
        $null = New-Item -ItemType Directory -Path $out
        Set-Content -LiteralPath (Join-Path $out 'keep.txt') -Value 'mine'
        $run = Invoke-Report -Parameters @{ Run = "$id"; OutDirectory = $out }
        $run.Thrown | Should -BeExactly "$out isn't empty; give a folder that is empty or not there yet."
        Get-Content -LiteralPath (Join-Path $out 'keep.txt') | Should -Be 'mine'
        $fake.Calls | Should -HaveCount 0
    }

    It 'falls back to the last 200 lines of the failed steps'' logs for a run with no report' {
        $fake.Report = $null
        $fake.DownloadCode = 1
        $fake.Log = @(1..250 | ForEach-Object { "log line $_" })
        $run = Invoke-Report -Parameters @{ Run = "$id" }
        $run.Code | Should -Be 0
        $fake.Calls[1] | Should -Be "run view $id --log-failed"
        $run.Lines[0] | Should -Be "Run $id has no CI report: it ran before the report existed, or its report job didn't run. The last lines of its failed steps' logs:"
        $run.Lines | Should -HaveCount 202
        $run.Lines[2] | Should -Be 'log line 51'
        $run.Lines[-1] | Should -Be 'log line 250'
    }

    It 'falls back to the logs when the download holds no report' {
        $fake.Report = $null
        $fake.Log = @('the only line')
        $run = Invoke-Report -Parameters @{ Run = "$id" }
        $run.Lines[-1] | Should -Be 'the only line'
    }

    It 'stops when it can''t read the failed steps either' {
        $fake.DownloadCode = 1
        $fake.ViewCode = 1
        (Invoke-Report -Parameters @{ Run = "$id" }).Thrown | Should -BeExactly "gh couldn't read run $id's failed steps."
    }

    It 'needs gh' {
        Mock Get-Command { $null } -ParameterFilter { $Name -eq 'gh' }
        (Invoke-Report).Thrown | Should -BeExactly 'gh, the GitHub CLI, is needed to read CI runs; install it and sign in with gh auth login.'
    }
}
