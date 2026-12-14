#Requires -Version 7.4
# runner/Invoke-CiRunner.ps1, run in this process. The "CI runners" scheduled task is never
# read or started: Get-ScheduledTask and Start-ScheduledTask are stand-in functions here, on
# every system, and the task they give names tests/fixtures/runner/CiRunner.StandIn.psm1,
# copied to a scratch folder whose path holds a space and a letter outside ASCII, whose
# functions write their names to a log file and touch nothing else.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../Scratch.psm1') -Force
    $runner = Join-Path $PSScriptRoot '../../runner/Invoke-CiRunner.ps1'
    $scratch = Get-ScratchFolder -Name 'ci-runner-test'
    $null = New-Item -ItemType Directory -Path $scratch
    $module = Join-Path $scratch 'CiRunner.StandIn.psm1'
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot '../fixtures/runner/CiRunner.StandIn.psm1') -Destination $module
    $saved = Save-Environment -Name 'CI_RUNNER_STANDIN_LOG', 'CI_RUNNER_STANDIN_STOPPING'
    $log = Join-Path $scratch 'calls.log'
    $env:CI_RUNNER_STANDIN_LOG = $log

    # The task the stand-ins give, and each call to them.
    $fake = @{ Task = $null; Started = [System.Collections.Generic.List[string]]::new() }
    function Get-ScheduledTask {
        [CmdletBinding()]
        param([string] $TaskName)
        if ($TaskName -eq 'CI runners') { $fake.Task }
    }
    function Start-ScheduledTask {
        [CmdletBinding(SupportsShouldProcess)]
        param([string] $TaskName)
        if ($PSCmdlet.ShouldProcess($TaskName, 'Start')) {
            $fake.Started.Add($TaskName)
        }
    }

    # A task as Get-ScheduledTask gives it, in the state given, running the module named.
    function Get-Task {
        param([string] $State = 'Ready', [string] $Arguments = "-NoProfile -Command `"Import-Module '$module'; Start-CiRunner`"")
        [pscustomobject]@{ TaskName = 'CI runners'; State = $State; Actions = @([pscustomobject]@{ Execute = 'pwsh.exe'; Arguments = $Arguments }) }
    }

    # Runs the script in this process; returns every line it wrote, the error it stopped
    # with, and the stand-in module's calls.
    function Invoke-Runner {
        param([string] $Action)
        Remove-Item -LiteralPath $log -ErrorAction SilentlyContinue
        $lines = [System.Collections.Generic.List[string]]::new()
        $thrown = $null
        try {
            & $runner -Action $Action *>&1 | Out-String -Stream | ForEach-Object { if ($_.Trim()) { $lines.Add($_.TrimEnd()) } }
        } catch {
            $thrown = "$_"
        }
        [pscustomobject]@{
            Lines  = $lines.ToArray()
            Output = $lines -join "`n"
            Thrown = $thrown
            Calls  = @(if (Test-Path -LiteralPath $log) { Get-Content -LiteralPath $log })
        }
    }
}

AfterAll {
    Remove-Module CiRunner.StandIn -ErrorAction SilentlyContinue
    Restore-Environment -Saved $saved
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Invoke-CiRunner.ps1' {
    BeforeEach {
        $fake.Task = Get-Task
        $fake.Started.Clear()
        Write-EnvironmentVariable -Name CI_RUNNER_STANDIN_STOPPING -Value $null
    }

    It 'starts the task, waits for the runners, then shows them' {
        $run = Invoke-Runner -Action Start
        $run.Thrown | Should -BeNullOrEmpty -Because $run.Output
        $fake.Started | Should -Be 'CI runners'
        $run.Calls | Should -Be @('Wait-CiRunner', 'Get-CiRunnerStatus')
        $run.Lines[0] | Should -Be 'Starting the runners; a first start builds the images, which takes a few minutes.'
        $run.Output | Should -BeLikeExactly '*runner-1*Idle*'
    }

    It 'only says so when the runners are running already' {
        $fake.Task = Get-Task -State 'Running'
        $run = Invoke-Runner -Action Start
        $run.Lines | Should -Be 'The runners are running already.'
        $fake.Started | Should -HaveCount 0
        $run.Calls | Should -Be 'Wait-CiIdleStop'
    }

    It 'starts runners that were stopping for want of jobs again, once they have stopped' {
        $fake.Task = Get-Task -State 'Running'
        $env:CI_RUNNER_STANDIN_STOPPING = '1'
        $run = Invoke-Runner -Action Start
        $run.Thrown | Should -BeNullOrEmpty -Because $run.Output
        $fake.Started | Should -Be 'CI runners'
        $run.Calls | Should -Be @('Wait-CiIdleStop', 'Wait-CiRunner', 'Get-CiRunnerStatus')
    }

    It 'stops the runners through the module the task names' {
        $run = Invoke-Runner -Action Stop
        $run.Calls | Should -Be 'Stop-CiRunner'
        $run.Lines | Should -Be 'The runners are stopped; jobs queue on GitHub until the next start.'
        $fake.Started | Should -HaveCount 0
    }

    It 'shows the runners' {
        $run = Invoke-Runner -Action Status
        $run.Calls | Should -Be 'Get-CiRunnerStatus'
        $run.Output | Should -BeLikeExactly '*Name*State*runner-1*Idle*'
    }

    It 'stops on a machine with no runners, saying how to set them up' {
        $fake.Task = $null
        (Invoke-Runner -Action Status).Thrown | Should -BeExactly 'This machine has no self-hosted runners. Set them up from shared-tooling with task runner:install (runner/README.md).'
    }

    It 'stops when the task names no module' {
        $fake.Task = Get-Task -Arguments '-NoProfile -File start.ps1'
        (Invoke-Runner -Action Status).Thrown | Should -BeExactly "The 'CI runners' task doesn't name the module it runs; run task runner:install in shared-tooling again."
    }

    It 'refuses an action it doesn''t know' {
        (Invoke-Runner -Action Restart).Thrown | Should -BeLikeExactly '*Action*'
    }
}
