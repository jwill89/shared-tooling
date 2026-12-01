#!/usr/bin/env pwsh
#Requires -Version 7.4

<#
.SYNOPSIS
    Tests runner/CiRunner.psm1's limits and its calls into WSL: what `task test:scripts`
    and CI's script-tests job run.

.DESCRIPTION
    Imports the module with its state folder in a scratch folder, then checks, inside the
    module's scope:

      Get-CiLimit    the limits the jobs share and each job's share of the CPUs, from a
                     config and a distro's processors and memory: the defaults, and each
                     setting given, too large or too small for the distro
      Read-CiConfig  the settings it refuses: Cpus, MaxJobs and JobCpus must each be a
                     whole number of 1 or more, IdleMinutes one of 0 or more, and Name
                     at most 32 long with WindowsRepos
      Remove-CiGitHubRunner
                     with gh swapped for a function in the module's scope: it deregisters
                     only this machine's runners, lists the ones GitHub keeps as running a
                     job in one warning, and warns apart for any other refusal
      Invoke-CiProcess
                     on this PowerShell as the program: output, standard input and the exit
                     code come through, and a program past its time limit is killed with
                     its child, also one that never reads its input
      Invoke-CiDistro, Wait-CiDistro, Wait-CiRunner, Get-CiRunnerStatus, Stop-CiStack
                     with Invoke-CiProcess and Test-CiDistro swapped for functions in the
                     module's scope that play the distro: a call past its time limit fails,
                     a running distro that doesn't answer is shut down once and started
                     again, a wait ends by its -TimeoutSeconds when every call hangs, and
                     neither the status nor a stop asks Docker in a distro that doesn't
                     answer
      Test-CiDistro, Test-CiJobRunning, Limit-CiCache, Stop-CiStack, Get-CiUnsafeRepo,
      Step-CiWindowsUpdate, Get-CiSourceDigest
                     with WSL, Docker, gh and the Windows scaler's stop swapped the same
                     way: WSL's list is read and its hang fails; a job counts from a
                     Windows job's folder or a Linux job's container, none in a distro
                     that isn't running and one when WSL doesn't answer; a stopped job's
                     container goes before the cache volume, and a volume Docker keeps is
                     noted; a stop shuts the distro down when GitHub can't be reached; a
                     public repo that doesn't hold outside contributors' runs for
                     approval is named, a private one isn't asked about; the Windows
                     scaler restarts on a new runner only once no Windows job runs, and
                     the older runner and build go after it; and a build's digest is
                     its files' in name order, CRs taken out, then its build arguments

    Prints ok or FAIL for each case, and exits 1 when any fails. Nothing here starts WSL,
    Docker or gh.

.EXAMPLE
    pwsh scripts/Test-CiRunner.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

$scratch = Join-Path ([IO.Path]::GetTempPath()) ('ci-runner-test-{0}' -f [guid]::NewGuid())
New-Item -ItemType Directory -Path $scratch | Out-Null
# The module keeps its state under USERPROFILE, which Linux doesn't set.
$userProfile = $env:USERPROFILE
$env:USERPROFILE = $scratch
$failed = 0
try {
    $module = Import-Module (Join-Path $PSScriptRoot '../runner/CiRunner.psm1') -PassThru -Force

    $limitCases = @(
        @{
            Name = 'by default, half the processors, two CPUs a job at least, and memory for 1.5 GB a job'
            Config = @{}; Processors = 32; MemoryTotal = 15GB
            Want = @{ Cpus = 16; AllowedCpus = '16-31'; MaxJobs = 7; JobCpus = 2 }
        }
        @{
            Name = 'by default with memory to spare, as many jobs as give each two CPUs'
            Config = @{}; Processors = 8; MemoryTotal = 64GB
            Want = @{ Cpus = 4; AllowedCpus = '4-7'; MaxJobs = 2; JobCpus = 2 }
        }
        @{
            Name = 'by default on two processors, one job on the last'
            Config = @{}; Processors = 2; MemoryTotal = 8GB
            Want = @{ Cpus = 1; AllowedCpus = '1-1'; MaxJobs = 1; JobCpus = 1 }
        }
        @{
            Name = 'Cpus above the processors is held to them'
            Config = @{ Cpus = 40 }; Processors = 32; MemoryTotal = 64GB
            Want = @{ Cpus = 32; AllowedCpus = '0-31'; MaxJobs = 16; JobCpus = 2 }
        }
        @{
            Name = 'Memory given sets MaxJobs'
            Config = @{ Memory = '6g' }; Processors = 32; MemoryTotal = 64GB
            Want = @{ Cpus = 16; MaxJobs = 4; JobCpus = 4 }
        }
        @{
            Name = 'more jobs than CPUs gives each one'
            Config = @{ Cpus = 16; MaxJobs = 20 }; Processors = 32; MemoryTotal = 64GB
            Want = @{ Cpus = 16; MaxJobs = 20; JobCpus = 1 }
        }
        @{
            Name = 'JobCpus given is each job''s share'
            Config = @{ JobCpus = 3 }; Processors = 32; MemoryTotal = 15GB
            Want = @{ Cpus = 16; MaxJobs = 7; JobCpus = 3 }
        }
        @{
            Name = 'JobCpus above Cpus is held to them'
            Config = @{ Cpus = 4; JobCpus = 8 }; Processors = 32; MemoryTotal = 64GB
            Want = @{ Cpus = 4; AllowedCpus = '28-31'; MaxJobs = 2; JobCpus = 4 }
        }
    )
    foreach ($case in $limitCases) {
        $limits = & $module { param($c, $p, $m) Get-CiLimit -Config $c -Processors $p -MemoryTotal $m } $case.Config $case.Processors $case.MemoryTotal
        $wrong = @($case.Want.Keys | Where-Object { "$($limits.$_)" -ne "$($case.Want[$_])" } |
                ForEach-Object { "$_ is $($limits.$_), not $($case.Want[$_])" })
        if ($wrong) {
            $failed++
            Write-Host "FAIL  Get-CiLimit: $($case.Name): $($wrong -join '; ')"
        } else {
            Write-Host "ok    Get-CiLimit: $($case.Name)"
        }
    }

    $configCases = @(
        @{ Name = 'a whole number of CPUs is taken'; Lines = 'Cpus = 8'; Error = '' }
        @{ Name = 'a share of the CPUs is taken'; Lines = 'JobCpus = 2'; Error = '' }
        @{ Name = 'a fraction of a CPU is refused'; Lines = 'Cpus = 2.5'; Error = "Cpus '2.5' isn't a whole number" }
        @{ Name = 'no CPUs is refused'; Lines = 'Cpus = 0'; Error = "Cpus '0' isn't a whole number" }
        @{ Name = 'a share of no CPUs is refused'; Lines = 'JobCpus = 0'; Error = "JobCpus '0' isn't a whole number" }
        @{ Name = 'a share in words is refused'; Lines = "JobCpus = 'two'"; Error = "JobCpus 'two' isn't a whole number" }
        @{ Name = 'no jobs is refused'; Lines = 'MaxJobs = 0'; Error = "MaxJobs '0' isn't a whole number" }
        @{ Name = 'an idle stop in minutes is taken'; Lines = 'IdleMinutes = 30'; Error = '' }
        @{ Name = 'no idle stop is taken'; Lines = 'IdleMinutes = 0'; Error = '' }
        @{ Name = 'a fraction of a minute idle is refused'; Lines = 'IdleMinutes = 1.5'; Error = "IdleMinutes '1.5' isn't a whole number of 0 or more" }
        @{ Name = 'an idle stop below 0 is refused'; Lines = 'IdleMinutes = -5'; Error = "IdleMinutes '-5' isn't a whole number of 0 or more" }
        @{ Name = 'an idle stop in words is refused'; Lines = "IdleMinutes = 'an hour'"; Error = "IdleMinutes 'an hour' isn't a whole number of 0 or more" }
        @{ Name = 'a name of 33 is taken without Windows repos'; Lines = "Name = 'abcdefghijklmnopqrstuvwxyz0123456'"; Error = '' }
        @{ Name = 'a name of 33 is refused with Windows repos'; Lines = "Name = 'abcdefghijklmnopqrstuvwxyz0123456'`n    WindowsRepos = @('app')"; Error = 'at most 32 long with WindowsRepos' }
        @{ Name = 'a name of 32 is taken with Windows repos'; Lines = "Name = 'abcdefghijklmnopqrstuvwxyz012345'`n    WindowsRepos = @('app')"; Error = '' }
    )
    $path = Join-Path $scratch 'runners.psd1'
    foreach ($case in $configCases) {
        Set-Content -LiteralPath $path -Value "@{`n    Owner = 'owner'`n    Repos = @('app')`n    $($case.Lines)`n}"
        $got = try {
            & $module { param($p) Read-CiConfig -Path $p } $path | Out-Null
            ''
        } catch {
            "$_"
        }
        $pass = if ($case.Error) { $got.Contains($case.Error) } else { -not $got }
        if ($pass) {
            Write-Host "ok    Read-CiConfig: $($case.Name)"
        } else {
            $failed++
            Write-Host "FAIL  Read-CiConfig: $($case.Name): $(if ($got) { $got } else { 'no error' })"
        }
    }

    # GitHub's answers for one repo: runner 1 still running a job, 2 removed, 3 refused for
    # another reason, and 4 another machine's.
    $removal = & $module {
        param($config)
        $script:ghCalls = [System.Collections.Generic.List[string]]::new()
        function script:gh {
            $line = $args -join ' '
            $script:ghCalls.Add($line)
            $code = 0
            $output = @()
            if ($line -match '^api repos/owner/app/actions/runners ') {
                $output = "1`twsl-busy`toffline`ttrue", "2`twsl-idle`toffline`tfalse", "3`twsl-down`toffline`tfalse", "4`tother-1`toffline`tfalse"
            } elseif ($line -match 'DELETE repos/owner/app/actions/runners/1$') {
                $code = 1
                $output = 'gh: Bad request - Runner wsl-busy is currently running a job and cannot be deleted. (HTTP 422)'
            } elseif ($line -match 'DELETE repos/owner/app/actions/runners/3$') {
                $code = 1
                $output = 'gh: Server Error (HTTP 500)'
            }
            # A function sets no exit code of its own, so the caller's check reads this one.
            Set-Variable -Name LASTEXITCODE -Value $code -Scope Global
            $output
        }
        try {
            $warnings = $null
            Remove-CiGitHubRunner -Config $config -All -WarningVariable warnings -WarningAction SilentlyContinue
            [pscustomobject]@{ Warnings = @($warnings | ForEach-Object { "$_" }); Calls = @($script:ghCalls) }
        } finally {
            Remove-Item -LiteralPath Function:\gh
        }
    } @{ Owner = 'owner'; Repos = @('app'); Name = 'wsl' }
    $deletes = @($removal.Calls | Where-Object { $_ -match 'DELETE' } | ForEach-Object { ($_ -split '/')[-1] })
    $removalCases = @(
        @{ Name = "deletes this machine's runners only"; Pass = ($deletes -join ',') -eq '1,2,3' }
        @{ Name = 'lists the runners GitHub keeps in one warning'; Pass = @($removal.Warnings | Where-Object { $_ -match 'kept 1 runner\(s\).*app/wsl-busy' }).Count -eq 1 }
        @{ Name = 'warns apart for any other refusal'; Pass = @($removal.Warnings | Where-Object { $_ -match "Couldn't deregister app/wsl-down: .*HTTP 500" }).Count -eq 1 }
        @{ Name = 'warns nothing else'; Pass = $removal.Warnings.Count -eq 2 }
    )
    foreach ($case in $removalCases) {
        if ($case.Pass) {
            Write-Host "ok    Remove-CiGitHubRunner: $($case.Name)"
        } else {
            $failed++
            Write-Host "FAIL  Remove-CiGitHubRunner: $($case.Name): deleted $($deletes -join ','); warned $($removal.Warnings -join ' | ')"
        }
    }

    # Invoke-CiProcess on this PowerShell as the program. The one killed starts a child
    # first and notes its process id, so the kill can be seen to reach it.
    $pwsh = [Environment]::ProcessPath
    $childFile = Join-Path $scratch 'child.pid'
    $run = & $module {
        param($pwsh, $childFile)
        $result = @{}
        $result.Output = @(Invoke-CiProcess -FilePath $pwsh -TimeoutSeconds 60 -InputText "one`ntwo" -ArgumentList @(
                '-NoProfile', '-Command', '[Console]::In.ReadToEnd().Trim(); [Console]::Error.WriteLine("on stderr"); exit 3'
            ))
        $result.Exit = $LASTEXITCODE
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $result.Killed = @(Invoke-CiProcess -FilePath $pwsh -TimeoutSeconds 10 -ArgumentList @(
                '-NoProfile', '-Command', (
                    "`$child = Start-Process -FilePath '$pwsh' -ArgumentList '-NoProfile', '-Command', 'Start-Sleep 120' -NoNewWindow -PassThru; " +
                    "Set-Content -LiteralPath '$childFile' -Value `$child.Id; 'started'; Start-Sleep 120")
            ))
        $result.KilledExit = $LASTEXITCODE
        $result.KilledSeconds = $clock.Elapsed.TotalSeconds
        $clock.Restart()
        Invoke-CiProcess -FilePath $pwsh -TimeoutSeconds 3 -InputText ('x' * 4MB) -ArgumentList '-NoProfile', '-Command', 'Start-Sleep 120' | Out-Null
        $result.UnreadExit = $LASTEXITCODE
        $result.UnreadSeconds = $clock.Elapsed.TotalSeconds
        [pscustomobject] $result
    } $pwsh $childFile
    $child = $null
    if (Test-Path -LiteralPath $childFile) {
        $childId = [int] (Get-Content -LiteralPath $childFile -Raw)
        foreach ($look in 1..10) {
            $child = Get-Process -Id $childId -ErrorAction SilentlyContinue
            if (-not $child) {
                break
            }
            Start-Sleep -Milliseconds 500
        }
        # One the kill missed doesn't outlive the test.
        $child | Stop-Process -Force -ErrorAction SilentlyContinue
    }
    $processCases = @(
        @{ Name = 'returns standard output, then standard error, as lines'; Pass = ($run.Output -join '|') -eq 'one|two|on stderr' }
        @{ Name = 'sets the exit code'; Pass = $run.Exit -eq 3 }
        @{ Name = 'kills a program past its time limit, by the limit'; Pass = $run.KilledExit -eq 124 -and $run.KilledSeconds -lt 20 -and ($run.Killed -join '|') -eq 'started' }
        @{ Name = "kills the program's child with it"; Pass = (Test-Path -LiteralPath $childFile) -and -not $child }
        @{ Name = "kills one that doesn't read its input, by the limit"; Pass = $run.UnreadExit -eq 124 -and $run.UnreadSeconds -lt 13 }
    )
    foreach ($case in $processCases) {
        if ($case.Pass) {
            Write-Host "ok    Invoke-CiProcess: $($case.Name)"
        } else {
            $failed++
            Write-Host ("FAIL  Invoke-CiProcess: {0}: output {1} (exit {2}); killed after {3:N1} s with {4} (exit {5}), child {6}; unread input stopped after {7:N1} s (exit {8})" -f
                $case.Name, ($run.Output -join '|'), $run.Exit, $run.KilledSeconds, ($run.Killed -join '|'), $run.KilledExit,
                $(if ($child) { "$($child.Id) still running" } elseif (Test-Path -LiteralPath $childFile) { 'gone' } else { 'never started' }),
                $run.UnreadSeconds, $run.UnreadExit)
        }
    }

    # The distro, played by functions in the module's scope that stand in for WSL: each
    # call is noted; `true` ends with the next of the scene's answers, 0 once they run
    # out; a docker command with the scene's exit code, after its whole time limit when
    # the scene hangs; the distro is listed as running when the scene says so; and gh
    # lists no runners.
    New-Item -ItemType Directory -Force -Path (Join-Path $scratch '.ci-runner/logs') | Out-Null
    $configPath = Join-Path $scratch 'runners.psd1'
    Set-Content -LiteralPath $configPath -Value "@{`n    Owner = 'owner'`n    Repos = @('app')`n}"
    $distroCases = & $module {
        param($configPath)
        $calls = [System.Collections.Generic.List[string]]::new()
        $replies = [System.Collections.Generic.Queue[int]]::new()
        $scene = @{}
        $results = [System.Collections.Generic.List[object]]::new()
        $log = Join-Path $script:LogDir 'supervisor.log'
        function Invoke-CiProcess {
            param([string] $FilePath, [string[]] $ArgumentList, [int] $TimeoutSeconds)
            $calls.Add("$FilePath $($ArgumentList -join ' ') [$TimeoutSeconds s]")
            $code = 0
            $output = @()
            if ($ArgumentList -contains 'docker') {
                if ($scene.Hang) {
                    Start-Sleep -Seconds $TimeoutSeconds
                }
                $code = $scene.Docker
            } elseif ($ArgumentList[-1] -eq 'true' -and $replies.Count) {
                $code = $replies.Dequeue()
                if ($code -notin 0, $script:TimeoutExit) {
                    $output = 'There is no distribution with the supplied name.'
                }
            }
            Set-Variable -Name LASTEXITCODE -Value $code -Scope Global
            $output
        }
        # None of these reads what it is called with.
        function Test-CiDistro { $scene.Listed }
        function Get-CiLoop { [pscustomobject]@{ Id = 4242 } }
        function gh { Set-Variable -Name LASTEXITCODE -Value 0 -Scope Global }
        function Use-Scene {
            param([int[]] $Answers = @(), [bool] $Listed = $true, [int] $Docker = 0, [switch] $Hang)
            $calls.Clear()
            $replies.Clear()
            $Answers | ForEach-Object { $replies.Enqueue($_) }
            $scene.Listed = $Listed
            $scene.Docker = $Docker
            $scene.Hang = [bool] $Hang
            Remove-Item -LiteralPath $log -ErrorAction SilentlyContinue
        }
        function Add-Case {
            # A case of the function $area names.
            param([string] $Name, [bool] $Pass, [string] $Said = '')
            $results.Add([pscustomobject]@{ Area = $area; Name = $Name; Pass = $Pass; Detail = "called $($calls -join '; '); said $Said" })
        }
        function Get-Thrown {
            param([scriptblock] $Run)
            try {
                & $Run 6>$null | Out-Null
                ''
            } catch {
                "$_"
            }
        }
        $terminate = 'wsl.exe --terminate ci-runner [60 s]'
        $config = Read-CiConfig -Path $configPath

        $area = 'Invoke-CiDistro'
        Use-Scene -Docker 124
        $said = Get-Thrown { Invoke-CiDistro -Distro 'ci-runner' -Command 'docker', 'ps' }
        Add-Case -Name 'runs the command as root, with two minutes by default' -Said $said -Pass (($calls -join ';') -eq 'wsl.exe -d ci-runner -u root --exec docker ps [120 s]')
        Add-Case -Name 'fails a call past its time limit, saying so' -Said $said -Pass ($said -match "'docker ps' didn't finish within 120 s in the ci-runner distro")
        Use-Scene -Docker 124
        $said = Get-Thrown { Invoke-CiDistro -Distro 'ci-runner' -Command 'docker', 'ps' -TimeoutSeconds 5 -AllowFailure }
        Add-Case -Name "with -AllowFailure, leaves it to the caller's exit code" -Said $said -Pass (-not $said -and $LASTEXITCODE -eq 124 -and @($calls)[0] -match '\[5 s\]$')

        $area = 'Wait-CiDistro'
        $answered = 'wsl.exe -d ci-runner -u root --exec true [60 s]'
        Use-Scene
        $said = Get-Thrown { Wait-CiDistro -Distro 'ci-runner' }
        Add-Case -Name 'returns once the distro answers, shutting nothing down' -Said $said -Pass (-not $said -and ($calls -join ';') -eq $answered)
        Use-Scene -Answers 124, 0
        $said = Get-Thrown { Wait-CiDistro -Distro 'ci-runner' }
        $noted = @(Get-Content -LiteralPath $log -ErrorAction SilentlyContinue | Where-Object { $_ -match "The ci-runner distro is running but didn't answer within 60 s, so it is being shut down and started again\.$" })
        Add-Case -Name "shuts a running distro that doesn't answer down and starts it again" -Said $said -Pass (-not $said -and ($calls -join ';') -eq "$answered;$terminate;$answered")
        Add-Case -Name 'notes the shutdown in supervisor.log' -Said $said -Pass ($noted.Count -eq 1)
        Use-Scene -Answers 124, 124
        $said = Get-Thrown { Wait-CiDistro -Distro 'ci-runner' }
        Add-Case -Name "fails when it still doesn't answer, after one shutdown" -Said $said -Pass ($said -match "didn't answer within 60 s" -and @($calls | Where-Object { $_ -eq $terminate }).Count -eq 1)
        Use-Scene -Answers (-1) -Listed $false
        $said = Get-Thrown { Wait-CiDistro -Distro 'ci-runner' }
        Add-Case -Name "fails with WSL's words for a distro that isn't running, shutting nothing down" -Said $said -Pass ($said -match 'There is no distribution' -and $terminate -notin $calls)

        $area = 'Wait-CiRunner'
        Use-Scene -Docker 124 -Hang
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $said = Get-Thrown { Wait-CiRunner -ConfigPath $configPath -TimeoutSeconds 3 }
        $seconds = $clock.Elapsed.TotalSeconds
        $limits = @($calls | ForEach-Object { [int] ($_ -replace '^.*\[(\d+) s\]$', '$1') })
        Add-Case -Name 'ends by its -TimeoutSeconds when every call hangs' -Said "$said (after $([Math]::Round($seconds, 1)) s)" -Pass ($seconds -lt 6 -and $limits.Count -ge 1 -and -not ($limits | Where-Object { $_ -gt 3 }))
        Add-Case -Name "says the distro doesn't answer" -Said $said -Pass ($said -match "The scaler wasn't up after 3 s\. The ci-runner distro doesn't answer")

        $area = 'Get-CiRunnerStatus'
        Use-Scene -Answers 124
        $shown = @(Get-CiRunnerStatus -ConfigPath $configPath 6>&1 | ForEach-Object { "$_" })
        Add-Case -Name "says the distro doesn't answer, asking Docker nothing" -Said ($shown -join ' | ') -Pass (@($shown | Where-Object { $_ -match "The ci-runner distro is running but doesn't answer" }).Count -eq 1 -and -not ($calls -match 'docker'))

        $area = 'Stop-CiStack'
        Use-Scene -Answers 124
        $said = Get-Thrown { Stop-CiStack -Config $config }
        Add-Case -Name "shuts a distro that doesn't answer down, asking Docker nothing" -Said $said -Pass (-not $said -and -not ($calls -match 'docker') -and @($calls)[-1] -eq $terminate)
        Add-Case -Name 'notes it in supervisor.log' -Said $said -Pass (@(Get-Content -LiteralPath $log -ErrorAction SilentlyContinue | Where-Object { $_ -match "The ci-runner distro doesn't answer, so it is shut down" }).Count -eq 1)
        Use-Scene
        $said = Get-Thrown { Stop-CiStack -Config $config }
        Add-Case -Name 'stops the scaler and the containers first in a distro that answers' -Said $said -Pass (-not $said -and ($calls -match 'docker stop') -and ($calls -match 'docker ps') -and @($calls)[-1] -eq $terminate)

        $results
    } $configPath
    foreach ($case in $distroCases) {
        if ($case.Pass) {
            Write-Host "ok    $($case.Area): $($case.Name)"
        } else {
            $failed++
            Write-Host "FAIL  $($case.Area): $($case.Name): $($case.Detail)"
        }
    }

    # WSL, Docker, gh and the Windows scaler's stop, played by functions in the module's
    # scope: Invoke-CiProcess answers each call with the first of the scene's rules whose
    # pattern matches its arguments (exit 0 and no output when none does), and gh with
    # the scene's answers by the start of its arguments.
    $fixCases = & $module {
        param($configPath)
        $calls = [System.Collections.Generic.List[string]]::new()
        $scene = @{ Rules = @(); Gh = @() }
        $results = [System.Collections.Generic.List[object]]::new()
        $log = Join-Path $script:LogDir 'supervisor.log'
        function Invoke-CiProcess {
            param([string] $FilePath, [string[]] $ArgumentList, [int] $TimeoutSeconds, [string] $InputText)
            $line = $ArgumentList -join ' '
            $calls.Add("$FilePath $line [$TimeoutSeconds s]$(if ($InputText) { ' with input' })")
            foreach ($rule in $scene.Rules) {
                if ($line -match $rule[0]) {
                    Set-Variable -Name LASTEXITCODE -Value $rule[1] -Scope Global
                    return $rule[2]
                }
            }
            Set-Variable -Name LASTEXITCODE -Value 0 -Scope Global
        }
        function gh {
            $line = $args -join ' '
            $calls.Add("gh $line")
            foreach ($answer in $scene.Gh) {
                if ($line.StartsWith($answer[0])) {
                    Set-Variable -Name LASTEXITCODE -Value $answer[1] -Scope Global
                    return $answer[2]
                }
            }
            Set-Variable -Name LASTEXITCODE -Value 0 -Scope Global
        }
        function Stop-CiWindowsScaler {
            [CmdletBinding(SupportsShouldProcess)]
            param()
            if ($PSCmdlet.ShouldProcess('the Windows scaler', 'Stop')) {
                $calls.Add('stop the windows scaler')
            }
        }
        function Use-Scene {
            param([object[]] $Rules = @(), [object[]] $Gh = @())
            $calls.Clear()
            $scene.Rules = $Rules
            $scene.Gh = $Gh
            Remove-Item -LiteralPath $log -ErrorAction SilentlyContinue
        }
        function Add-Case {
            param([string] $Name, [bool] $Pass, [string] $Said = '')
            $results.Add([pscustomobject]@{ Area = $area; Name = $Name; Pass = $Pass; Detail = "called $($calls -join '; '); said $Said" })
        }
        function Get-Thrown {
            param([scriptblock] $Run)
            try {
                & $Run 6>$null | Out-Null
                ''
            } catch {
                "$_"
            }
        }
        $listed = , @('--list --running --quiet', 0, @('Ubuntu', 'ci-runner', ''))
        $config = Read-CiConfig -Path $configPath
        $jobs = Join-Path $script:WindowsDir 'jobs'

        $area = 'Test-CiDistro'
        Use-Scene -Rules (, @('--list --quiet', 0, @('Ubuntu', 'ci-runner', '')))
        Add-Case -Name 'finds a distro in the list WSL gives' -Pass ((Test-CiDistro -Distro 'ci-runner') -and -not (Test-CiDistro -Distro 'other'))
        Use-Scene -Rules (, @('--list', 255, 'Windows Subsystem for Linux has no installed distributions.'))
        Add-Case -Name 'finds none when WSL has no distros' -Pass (-not (Test-CiDistro -Distro 'ci-runner'))
        Use-Scene -Rules (, @('--list', 124, @()))
        $said = Get-Thrown { Test-CiDistro -Distro 'ci-runner' -Running }
        Add-Case -Name "fails when WSL doesn't list its distros in time" -Said $said -Pass ($said -match "WSL didn't list its distros within 30 s")

        $area = 'Test-CiJobRunning'
        New-Item -ItemType Directory -Force -Path (Join-Path $jobs 'wsl-windows-1') | Out-Null
        Use-Scene
        Add-Case -Name "counts a Windows job's folder, asking WSL nothing" -Pass ((Test-CiJobRunning -Config $config -Kind Windows) -and (Test-CiJobRunning -Config $config) -and -not $calls.Count)
        Remove-Item -LiteralPath (Join-Path $jobs 'wsl-windows-1') -Recurse -Force
        Use-Scene -Rules (, @('--list --running --quiet', 0, @('Ubuntu')))
        Add-Case -Name "counts none in a distro that isn't running, without starting it" -Pass (-not (Test-CiJobRunning -Config $config) -and -not ($calls -match 'docker|--exec'))
        Use-Scene -Rules ($listed + , @('docker ps', 0, 'f00d'))
        Add-Case -Name "counts a Linux job's container" -Pass ((Test-CiJobRunning -Config $config -Kind Linux) -and -not (Test-CiJobRunning -Config $config -Kind Windows))
        Use-Scene -Rules (, @('--list', 124, @()))
        Add-Case -Name "counts one when WSL doesn't answer" -Pass (Test-CiJobRunning -Config $config)

        $area = 'Limit-CiCache'
        Use-Scene -Rules ($listed + @(
                , @('du -sb', 0, '40000000000')
                , @('status=exited', 0, 'dead1')
                , @('docker ps --quiet --filter label=ci-runner\.job$', 0, @())
                , @('docker volume rm', 1, 'Error response from daemon: remove ci-cache: volume is in use')
            ))
        $said = Get-Thrown { Limit-CiCache -Config $config }
        $removed = [array]::IndexOf($calls.ToArray(), @($calls | Where-Object { $_ -match 'docker rm --force dead1 ' })[0])
        $volume = [array]::IndexOf($calls.ToArray(), @($calls | Where-Object { $_ -match 'docker volume rm' })[0])
        Add-Case -Name "removes a stopped job's container before the volume" -Said $said -Pass ($removed -ge 0 -and $volume -gt $removed)
        Add-Case -Name 'notes a volume Docker keeps, and goes on' -Said $said -Pass (-not $said -and @(Get-Content -LiteralPath $log -ErrorAction SilentlyContinue | Where-Object { $_ -match "Couldn't empty the Linux jobs' cache.*volume is in use" }).Count -eq 1)

        $area = 'Stop-CiStack'
        Use-Scene -Rules $listed -Gh (, @('api repos/owner/app/actions/runners', 1, 'error connecting to api.github.com'))
        $said = Get-Thrown { Stop-CiStack -Config $config }
        Add-Case -Name "shuts the distro down when GitHub can't be reached" -Said $said -Pass (-not $said -and @($calls)[-1] -match '--terminate ci-runner')
        Add-Case -Name 'notes the registrations left in supervisor.log' -Said $said -Pass (@(Get-Content -LiteralPath $log -ErrorAction SilentlyContinue | Where-Object { $_ -match "Couldn't deregister this machine's runners.*error connecting" }).Count -eq 1)

        $area = 'Get-CiUnsafeRepo'
        $owned = @{ Owner = 'owner'; Repos = @('open', 'weak', 'closed'); Name = 'wsl' }
        Use-Scene -Gh @(
            , @('api repos/owner/open/actions', 0, 'all_external_contributors')
            , @('api repos/owner/open', 0, 'public')
            , @('api repos/owner/weak/actions', 0, 'first_time_contributors')
            , @('api repos/owner/weak', 0, 'public')
            , @('api repos/owner/closed', 0, 'private')
        )
        $unsafe = @(Get-CiUnsafeRepo -Config $owned)
        Add-Case -Name "lists a public repo that doesn't hold every outside contributor's runs" -Said ($unsafe -join ', ') -Pass (($unsafe -join ',') -eq 'weak (first_time_contributors)')
        Add-Case -Name "asks nothing more of a private repo" -Pass (-not ($calls -match 'closed/actions'))
        Add-Case -Name 'names the setting that fixes it' -Pass ((Get-CiRefusal -Config $owned -Unsafe $unsafe) -match 'approval_policy=all_external_contributors.*step 5')
        Use-Scene -Gh (, @('api repos/owner/open', 1, 'HTTP 502'))
        $said = Get-Thrown { Get-CiUnsafeRepo -Config $owned }
        Add-Case -Name "fails when GitHub can't say" -Said $said -Pass ($said -match "Couldn't read whether open is public: HTTP 502")

        $area = 'Step-CiWindowsUpdate'
        $bin = Join-Path $script:WindowsDir 'bin'
        $old = Join-Path $script:WindowsDir 'runner-1.0.0'
        $new = Join-Path $script:WindowsDir 'runner-2.0.0'
        New-Item -ItemType Directory -Force -Path $old, $new, $bin, (Join-Path $jobs 'wsl-windows-2') | Out-Null
        Set-Content -LiteralPath (Join-Path $bin 'scaler-aaa.exe'), (Join-Path $bin 'scaler-bbb.exe') -Value 'exe'
        $next = [pscustomobject]@{ RunnerDir = $new; Scaler = Join-Path $bin 'scaler-bbb.exe' }
        Use-Scene
        $moved = Step-CiWindowsUpdate -Config $config -Next $next
        Add-Case -Name 'waits while a Windows job runs' -Pass (-not $moved -and -not $calls.Count -and (Test-Path -LiteralPath $old))
        Remove-Item -LiteralPath (Join-Path $jobs 'wsl-windows-2') -Recurse -Force
        Use-Scene
        $moved = Step-CiWindowsUpdate -Config $config -Next $next 6>$null
        $left = @(Get-ChildItem -LiteralPath $script:WindowsDir -Directory -Filter 'runner-*') + @(Get-ChildItem -LiteralPath $bin -File) | ForEach-Object Name
        Add-Case -Name 'restarts the scaler once none runs, then removes the older runner and build' -Said ($left -join ', ') -Pass ($moved -and ($calls -join ';') -eq 'stop the windows scaler' -and ($left -join ',') -eq 'runner-2.0.0,scaler-bbb.exe')

        $area = 'Get-CiSourceDigest'
        $expected = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes("a.go`ny`0b.go`nx`n`0ARG=1"))).Substring(0, 12).ToLowerInvariant()
        Add-Case -Name 'digests the files in name order, CRs out, then the extras' -Pass ((Get-CiSourceDigest -Files @{ 'b.go' = "x`r`n"; 'a.go' = 'y' } -Extra 'ARG=1') -eq $expected)
        $results
    } $configPath
    foreach ($case in $fixCases) {
        if ($case.Pass) {
            Write-Host "ok    $($case.Area): $($case.Name)"
        } else {
            $failed++
            Write-Host "FAIL  $($case.Area): $($case.Name): $($case.Detail)"
        }
    }
} finally {
    $env:USERPROFILE = $userProfile
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}
exit $(if ($failed) { 1 } else { 0 })
