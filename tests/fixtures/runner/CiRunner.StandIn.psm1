#Requires -Version 7.4
<#
.SYNOPSIS
A stand-in for runner/CiRunner.psm1, as the "CI runners" task names it: each function writes
its name to the file CI_RUNNER_STANDIN_LOG names and touches nothing else.
#>

$ErrorActionPreference = 'Stop'

function Write-StandInCall {
    param([string]$Name)
    if ($env:CI_RUNNER_STANDIN_LOG) {
        Add-Content -LiteralPath $env:CI_RUNNER_STANDIN_LOG -Value $Name
    }
}

function Wait-CiRunner {
    <#
    .SYNOPSIS
    Writes its name to the log, as waiting for the runners.
    #>
    Write-StandInCall -Name 'Wait-CiRunner'
}

function Wait-CiIdleStop {
    <#
    .SYNOPSIS
    Writes its name to the log, as waiting out an idle stop, and says the runners are still
    running unless CI_RUNNER_STANDIN_STOPPING is set.
    #>
    Write-StandInCall -Name 'Wait-CiIdleStop'
    -not $env:CI_RUNNER_STANDIN_STOPPING
}

function Get-CiRunnerStatus {
    <#
    .SYNOPSIS
    Writes its name to the log and gives one idle runner.
    #>
    Write-StandInCall -Name 'Get-CiRunnerStatus'
    [pscustomobject]@{ Name = 'runner-1'; State = 'Idle' }
}

function Stop-CiRunner {
    <#
    .SYNOPSIS
    Writes its name to the log, as stopping the runners.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param()
    if ($PSCmdlet.ShouldProcess('the runners', 'Stop')) {
        Write-StandInCall -Name 'Stop-CiRunner'
    }
}

Export-ModuleMember -Function Wait-CiRunner, Wait-CiIdleStop, Get-CiRunnerStatus, Stop-CiRunner
